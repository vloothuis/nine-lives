import Foundation
import Testing
@testable import ResticKit
@testable import NineLivesCore

@Suite struct VersionsTests {
    func archive(_ n: Int, host: String = "a") -> ArchiveInfo {
        ArchiveInfo(id: "\(host)\(n)", name: "", date: Date(timeIntervalSince1970: Double(n) * 3600), host: host)
    }
    func item(_ a: ArchiveInfo, _ id: String, kind: SnapshotItem.Kind = .file) -> SnapshotItem {
        SnapshotItem(snapshotID: a.id, kind: kind, contentID: id, size: 1, modified: nil)
    }

    @Test func groupsOnlyBackupsInARow() {
        let a = (1...7).map { archive($0) }
        // Changed back in 4, away in 5, and a folder with the same ID in 7.
        let items = [item(a[0], "x"), item(a[1], "x"), item(a[2], "y"), item(a[3], "x"), item(a[5], "x"), item(a[6], "x", kind: .dir)]
        let v = BackupEngine.group(items, in: a.reversed())
        #expect(v.map(\.newest.id) == ["a7", "a6", "a4", "a3", "a2"])
        #expect(v.last?.oldest.id == "a1" && v.last?.backups == 2)
        #expect(BackupEngine.group([], in: a).isEmpty)
        let gap = BackupEngine.group([item(a[0], "x"), item(a[2], "x")], in: Array(a[...2]), unreadable: [a[1].id])
        #expect(gap.map(\.backups) == [2], "an unreadable backup does not split a version")
    }

    @Test func judgesEachMacApart() {
        let all = (1...3).flatMap { [archive($0), archive($0, host: "b")] }
        let v = BackupEngine.group(all.map { item($0, $0.host!) }, in: all)
        #expect(v.count == 2 && v.allSatisfy { $0.backups == 3 })
    }

    @Test func listsAndRestoresAnOldVersion() async throws {
        let bin = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Engine/target/release/nl-engine")
        guard FileManager.default.isExecutableFile(atPath: bin.path) else { return }
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appendingPathComponent("home"), vol = root.appendingPathComponent("disk")
        for d in [home, vol] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        let cache = root.appendingPathComponent("cache")
        let engine = BackupEngine(
            restic: Restic(binary: try #require(ResticBinary.locate(bundleResources: nil)), cacheDirectory: cache),
            engine: Engine(binary: bin, cacheDirectory: cache), secrets: MemorySecretStore(),
            catalogs: CatalogStore(directory: root.appendingPathComponent("catalogs")))
        let volume = fakeVolume(at: vol, encrypted: false)
        let disk = try await engine.createDisk(on: volume, passphrase: "secret")
        let repo = try engine.repo(for: disk, on: volume)
        // Composed letters, written without Foundation, which would decompose them.
        let name = "no[t]es \u{E9}.txt"
        let path = home.path + "/" + name
        for text in ["first", "second", "second"] {
            let fd = open(path, O_CREAT | O_TRUNC | O_WRONLY, 0o644)
            #expect(fd >= 0 && write(fd, text, text.utf8.count) == text.utf8.count)
            close(fd)
            _ = try await engine.restic.executeChecked(["backup", "--tag", BackupEngine.tag, home.path], repo: repo)
        }
        let archives = try await engine.archives(disk: disk, on: volume)
        let entry = CatalogEntry(path: String(path.dropFirst()), name: name, isDirectory: false, isSymlink: false, size: 0, modified: nil)
        let list = try await engine.versions(of: entry, in: archives, disk: disk, on: volume)
        #expect(list.unreadable == 0 && list.versions.map(\.backups) == [2, 1])
        let old = try #require(list.versions.last)
        #expect(old.item.size == 5 && old.item.modified != nil)
        let r = try await engine.restore(entries: [old.entry(at: entry.path)], from: old.newest, disk: disk, on: volume, target: .folder(root.appendingPathComponent("out")))
        #expect(try String(contentsOf: #require(r.location).appendingPathComponent(name), encoding: .utf8) == "first")
    }
}

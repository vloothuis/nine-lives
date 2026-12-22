import Foundation
import Testing
@testable import ResticKit
@testable import NineLivesCore

@Suite struct RestoreTests {
    /// A folder with files that is backed up once. `live` is the original location.
    final class Fixture {
        let root: URL, live: URL, trash: URL
        let volume: VolumeInfo, disk: KnownDisk, engine: BackupEngine, repo: ResticRepo
        let fm = FileManager.default

        init() async throws {
            root = try tempDir()
            live = root.appendingPathComponent("live")
            trash = root.appendingPathComponent("trash")
            let vol = root.appendingPathComponent("disk")
            for d in [live, vol, trash] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
            let bin = try #require(ResticBinary.locate(bundleResources: nil))
            engine = BackupEngine(
                restic: Restic(binary: bin, cacheDirectory: root.appendingPathComponent("cache")), secrets: MemorySecretStore(),
                catalogs: CatalogStore(directory: root.appendingPathComponent("catalogs")), restoreRecord: root.appendingPathComponent("restoring.txt"))
            volume = fakeVolume(at: vol, encrypted: false)
            disk = try await engine.createDisk(on: volume, passphrase: "secret")
            repo = try engine.repo(for: disk, on: volume)
        }

        deinit {
            let p = RestorePlacer(staging: root, archiveDate: Date())
            p.prepare(failed: [])
            try? fm.removeItem(at: root)
        }

        func write(_ name: String, _ text: String) throws {
            let u = live.appendingPathComponent(name)
            try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: u, atomically: false, encoding: .utf8)
        }
        func read(_ name: String) -> String? { try? String(contentsOf: live.appendingPathComponent(name), encoding: .utf8) }

        func backUp() async throws -> ArchiveInfo {
            _ = try await engine.restic.executeChecked(["backup", "--tag", BackupEngine.tag, live.path], repo: repo)
            return try #require(try await engine.archives(disk: disk, on: volume).first)
        }

        /// Damages the pack with the content of a large file.
        func damageLargePack() throws {
            let packs = try #require(fm.enumerator(at: repo.url.appendingPathComponent("data"), includingPropertiesForKeys: [.fileSizeKey]))
                .compactMap { $0 as? URL }.filter { ((try? $0.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) > 1_000_000 }
            let pack = try #require(packs.first)
            chmod(pack.path, 0o600)
            let h = try FileHandle(forWritingTo: pack)
            try h.seek(toOffset: 500_000)
            try h.write(contentsOf: Data(repeating: 0, count: 100))
            try h.close()
        }

        /// The ID of a folder's tree blob.
        func treeID(of name: String, in archive: ArchiveInfo) async throws -> String {
            struct Tree: Decodable { struct Node: Decodable { var name: String; var subtree: String? }; var nodes: [Node] }
            let out = try await engine.restic.executeChecked(["cat", "tree", archive.id + ":" + live.path], repo: repo).stdout
            return try #require(try JSONDecoder().decode(Tree.self, from: out).nodes.first { $0.name == name }?.subtree)
        }

        /// Overwrites one blob in its pack, and removes the cache that still has it.
        func damageBlob(_ id: String) async throws {
            struct Index: Decodable {
                struct Pack: Decodable { var id: String; var blobs: [Blob] }
                struct Blob: Decodable { var id: String; var offset: Int; var length: Int }
                var packs: [Pack]
            }
            for name in try fm.contentsOfDirectory(atPath: repo.url.path + "/index") {
                let out = try await engine.restic.executeChecked(["cat", "index", name], repo: repo).stdout
                for pack in try JSONDecoder().decode(Index.self, from: out).packs {
                    guard let blob = pack.blobs.first(where: { $0.id == id }) else { continue }
                    let file = repo.url.path + "/data/" + pack.id.prefix(2) + "/" + pack.id
                    chmod(file, 0o600)
                    let h = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
                    try h.seek(toOffset: UInt64(blob.offset))
                    try h.write(contentsOf: Data(repeating: 0, count: blob.length))
                    try h.close()
                    try fm.removeItem(at: root.appendingPathComponent("cache"))
                    return
                }
            }
            Issue.record("no pack holds \(id)")
        }

        func entry(_ name: String, directory: Bool = false) -> CatalogEntry {
            let path = String(live.path.dropFirst()) + (name.isEmpty ? "" : "/" + name)
            return CatalogEntry(path: path, name: (path as NSString).lastPathComponent, isDirectory: directory, isSymlink: false, size: 0, modified: nil)
        }

        /// Restores with restic, then places with a home and a Trash inside the test folder.
        func place(_ archive: ArchiveInfo, _ entries: [CatalogEntry], _ conflict: RestoreConflict) async throws -> RestoreResult {
            let staging = try RestoreStaging(near: live, record: nil)
            defer { staging.remove() }
            let failed = try await engine.restic.restore(repo: repo, snapshot: archive.id, paths: entries.map(\.path), destination: staging.url)
            let p = RestorePlacer(staging: staging.url, archiveDate: archive.date)
            p.home = root
            p.trash = { [trash, fm] in try fm.moveItem(at: $0, to: trash.appendingPathComponent($0.lastPathComponent)) }
            p.prepare(failed: failed)
            for e in entries { conflict == .replace ? p.placeReplacing(e) : p.placeKeepingBoth(e) }
            p.finish()
            return p.result
        }

        /// The text of a replaced file in the Trash.
        func trashed(_ name: String) -> String? {
            guard let folder = try? fm.contentsOfDirectory(atPath: trash.path).first else { return nil }
            return try? String(contentsOfFile: trash.path + "/" + folder + live.path + "/" + name, encoding: .utf8)
        }
    }

    @Test func replaceMergesFoldersAndKeepsWhatItReplaces() async throws {
        let f = try await Fixture()
        try f.write("docs/same.txt", "same")
        try f.write("docs/a.txt", "old a")
        try f.write("docs/gone.txt", "gone")
        let archive = try await f.backUp()
        try f.write("docs/a.txt", "newer work")
        try f.write("docs/extra.txt", "not in the backup")
        try f.fm.removeItem(at: f.live.appendingPathComponent("docs/gone.txt"))
        let inode = try f.fm.attributesOfItem(atPath: f.live.path + "/docs/same.txt")[.systemFileNumber] as? Int

        let r = try await f.place(archive, [f.entry("docs", directory: true)], .replace)
        #expect(r.problems.isEmpty && r.replaced == 1 && r.replacedLeft.isEmpty)
        #expect(f.read("docs/a.txt") == "old a" && f.read("docs/gone.txt") == "gone" && f.read("docs/extra.txt") == "not in the backup")
        #expect(f.trashed("docs/a.txt") == "newer work")
        #expect(try f.fm.attributesOfItem(atPath: f.live.path + "/docs/same.txt")[.systemFileNumber] as? Int == inode, "an equal file is left alone")
    }

    @Test func keepBothNeverTouchesTheCurrentItem() async throws {
        let f = try await Fixture()
        try f.write("report.tar.gz", "old")
        try f.write("dir.d/x", "old x")
        let archive = try await f.backUp()
        try f.write("report.tar.gz", "new")
        let stamp = RestorePlacer.stamp(archive.date)
        for _ in 0..<2 {
            let r = try await f.place(archive, [f.entry("report.tar.gz"), f.entry("dir.d", directory: true)], .keepBoth)
            #expect(r.problems.isEmpty && r.replaced == 0)
        }
        #expect(f.read("report.tar.gz") == "new")
        #expect(f.read("report.tar (backup \(stamp)).gz") == "old" && f.read("report.tar (backup \(stamp)) 2.gz") == "old")
        #expect(f.read("dir.d (backup \(stamp))/x") == "old x")
        try f.fm.removeItem(at: f.live.appendingPathComponent("report.tar.gz"))
        _ = try await f.place(archive, [f.entry("report.tar.gz")], .keepBoth)
        #expect(f.read("report.tar.gz") == "old", "a free name is used as it is")
    }

    @Test func namesWithPatternAndControlCharacters() async throws {
        let f = try await Fixture()
        let names = ["*\u{FE0F}\u{20E3} key.txt", "[\u{301}x.txt", "we[i]rd*.txt", "q?.txt", "back\\slash.txt", "line\nbreak.txt", "u\u{2028}2028.txt", "n\u{85}el.txt", "$HOME `id`.txt", "!not.txt", " space ", "#hash"]
        for n in names { try f.write(n, "content of \(n)") }
        try f.write("weirdZ.txt", "wrong")
        try f.write("qa.txt", "wrong")
        let archive = try await f.backUp()
        let out = f.root.appendingPathComponent("out")
        let r = try await f.engine.restore(entries: names.map { f.entry($0) }, from: archive, disk: f.disk, on: f.volume, target: .folder(out))
        #expect(r.problems.isEmpty)
        let folder = try #require(r.location)
        #expect(try Set(f.fm.contentsOfDirectory(atPath: folder.path)) == Set(names))
        for n in names { #expect(try String(contentsOf: folder.appendingPathComponent(n), encoding: .utf8) == "content of \(n)") }
        #expect(!f.fm.fileExists(atPath: f.root.path + "/restoring.txt"), "the record goes when the restore ends")
    }

    @Test func linksAreNotFollowed() async throws {
        let f = try await Fixture()
        try f.write("dir/file", "from backup")
        try f.fm.createSymbolicLink(atPath: f.live.path + "/link", withDestinationPath: "/etc/hosts")
        let archive = try await f.backUp()
        let outside = f.root.appendingPathComponent("outside")
        try f.fm.createDirectory(at: outside, withIntermediateDirectories: true)
        try "precious".write(to: outside.appendingPathComponent("file"), atomically: true, encoding: .utf8)
        try f.fm.removeItem(at: f.live.appendingPathComponent("dir"))
        try f.fm.createSymbolicLink(at: f.live.appendingPathComponent("dir"), withDestinationURL: outside)
        try f.fm.removeItem(at: f.live.appendingPathComponent("link"))
        try f.write("link", "a file now")

        let r = try await f.place(archive, [f.entry("dir", directory: true), f.entry("link")], .replace)
        #expect(r.problems.isEmpty && r.replaced == 2)
        #expect(try String(contentsOf: outside.appendingPathComponent("file"), encoding: .utf8) == "precious")
        #expect(f.read("dir/file") == "from backup")
        #expect(try f.fm.destinationOfSymbolicLink(atPath: f.live.path + "/link") == "/etc/hosts")
    }

    @Test func packagesAreReplacedAsAWhole() async throws {
        let f = try await Fixture()
        try f.write("Tool.app/Contents/Info.plist", "old")
        let archive = try await f.backUp()
        try f.write("Tool.app/Contents/Info.plist", "new")
        try f.write("Tool.app/Contents/new-part", "x")
        let r = try await f.place(archive, [f.entry("", directory: true)], .replace)
        #expect(r.problems.isEmpty && r.replaced == 1)
        #expect(f.read("Tool.app/Contents/Info.plist") == "old" && f.read("Tool.app/Contents/new-part") == nil)
        #expect(f.trashed("Tool.app/Contents/new-part") == "x")
    }

    @Test func databaseLogsMoveWithTheirDatabase() async throws {
        let f = try await Fixture()
        try f.write("x.db", "old database")
        try f.write("y.db", "unchanged")
        let archive = try await f.backUp()
        try f.write("x.db", "new database")
        let magic = Data([0x37, 0x7F, 0x06, 0x82])
        try (magic + Data("new log".utf8)).write(to: f.live.appendingPathComponent("x.db-wal"))
        try f.write("x.db-shm", "index")
        try f.write("x.db-journal", "not a database log")
        try (magic + Data("log of y".utf8)).write(to: f.live.appendingPathComponent("y.db-wal"))
        let r = try await f.place(archive, [f.entry("", directory: true)], .replace)
        #expect(r.problems.isEmpty)
        #expect(f.read("x.db") == "old database" && f.read("x.db-shm") == nil && f.trashed("x.db-shm") == "index")
        #expect(!f.fm.fileExists(atPath: f.live.path + "/x.db-wal") && f.read("x.db-journal") == "not a database log")
        #expect(f.fm.fileExists(atPath: f.live.path + "/y.db-wal"), "the log belongs to the current database, which stays")
    }

    @Test func readOnlyFoldersKeepTheirPermissions() async throws {
        let f = try await Fixture()
        try f.write("ro/inner/f", "x")
        chmod(f.live.path + "/ro/inner", 0o555)
        chmod(f.live.path + "/ro", 0o500)
        let archive = try await f.backUp()
        let out = f.root.appendingPathComponent("out")
        let r = try await f.engine.restore(entries: [f.entry("ro", directory: true)], from: archive, disk: f.disk, on: f.volume, target: .folder(out))
        #expect(r.problems.isEmpty)
        let ro = try #require(r.location).path + "/ro"
        #expect(try f.fm.attributesOfItem(atPath: ro)[.posixPermissions] as? Int == 0o500)
        #expect(try f.fm.attributesOfItem(atPath: ro + "/inner")[.posixPermissions] as? Int == 0o555)
        #expect(try String(contentsOfFile: ro + "/inner/f", encoding: .utf8) == "x")
    }

    @Test func lockedFilesAreReportedAndStay() async throws {
        let f = try await Fixture()
        try f.write("locked", "old")
        try f.write("other", "old")
        let archive = try await f.backUp()
        try f.write("locked", "new")
        try f.write("other", "new")
        chflags(f.live.path + "/locked", UInt32(UF_IMMUTABLE))
        defer { chflags(f.live.path + "/locked", 0) }
        let r = try await f.place(archive, [f.entry("", directory: true)], .replace)
        #expect(r.problems.map(\.path) == [f.entry("locked").path] && r.replaced == 1)
        #expect(f.read("locked") == "new" && f.read("other") == "old")
    }

    @Test func aDamagedFileNeverReplacesAGoodOne() async throws {
        let f = try await Fixture()
        let bytes = { Data((0..<3_000_000).map { _ in UInt8.random(in: 0...255) }) }
        try f.write("good.txt", "old")
        _ = try await f.backUp()
        try bytes().write(to: f.live.appendingPathComponent("big.bin"))
        let archive = try await f.backUp()
        try f.damageLargePack()
        try f.write("good.txt", "new")
        let current = bytes()
        try current.write(to: f.live.appendingPathComponent("big.bin"))

        let r = try await f.place(archive, [f.entry("", directory: true)], .replace)
        #expect(r.problems.map(\.path) == [f.entry("big.bin").path])
        #expect(try Data(contentsOf: f.live.appendingPathComponent("big.bin")) == current)
        #expect(f.read("good.txt") == "old", "the other items are restored")

        // The restore test after a backup must fail on such a file too.
        var disk = f.disk
        disk.lastBackupSample = BackupSample(snapshotID: archive.id, files: [SampledFile(path: f.entry("big.bin").path, size: 3_000_000)])
        #expect(try await !f.engine.verify(disk: disk, on: f.volume, status: { _ in }).problems.filter { $0.contains("big.bin") }.isEmpty)
    }

    @Test func hardLinksAndPackagesWithDamageStayAsTheyAre() async throws {
        let f = try await Fixture()
        try f.write("Lib.app/Contents/Info.plist", "old")
        // The backup has the composed form of this name, and the damage is reported in that form.
        #expect(RestorePlacer.damageMatches("a/caf\u{E9}.app/x", item: "a/cafe\u{301}.app"))
        try Data((0..<3_000_000).map { _ in UInt8.random(in: 0...255) }).write(to: f.live.appendingPathComponent("Lib.app/Contents/data"))
        try f.fm.linkItem(atPath: f.live.path + "/Lib.app/Contents/data", toPath: f.live.path + "/xattr.bin")
        try f.fm.linkItem(atPath: f.live.path + "/xattr.bin", toPath: f.live.path + "/zlink.bin")
        let archive = try await f.backUp()
        try f.damageLargePack()
        for n in ["Lib.app/Contents/data", "xattr.bin", "zlink.bin"] {
            try f.fm.removeItem(atPath: f.live.path + "/" + n)
            try f.write(n, "good")
        }
        let r = try await f.place(archive, [f.entry("", directory: true)], .replace)
        #expect(r.replaced == 0)
        #expect(Set(r.problems.map(\.path)) == Set(["Lib.app", "Lib.app/Contents/data", "xattr.bin", "zlink.bin"].map { f.entry($0).path }))
        for n in ["Lib.app/Contents/data", "xattr.bin", "zlink.bin"] { #expect(f.read(n) == "good") }
    }

    @Test func aDamagedFolderDoesNotStopTheRest() async throws {
        let f = try await Fixture()
        try f.write("good/a", "a")
        try f.write("bad/b", "b")
        let archive = try await f.backUp()
        let hash = try await f.treeID(of: "bad", in: archive)
        try await f.damageBlob(hash)
        let r = try await f.engine.restore(
            entries: [f.entry("", directory: true)], from: archive, disk: f.disk, on: f.volume, target: .folder(f.root.appendingPathComponent("out")))
        #expect(!r.problems.isEmpty && r.problems.allSatisfy { $0.path.hasPrefix(f.entry("bad").path) })
        #expect(try String(contentsOfFile: #require(r.location).path + "/live/good/a", encoding: .utf8) == "a")
    }

    @Test func aFolderIsNotReplacedByAFileAndAnEqualPackageStays() async throws {
        let f = try await Fixture()
        try f.write("thing", "a file")
        try f.write("Same.app/Contents/x", "x")
        let archive = try await f.backUp()
        try f.fm.removeItem(atPath: f.live.path + "/thing")
        try f.write("thing/inside", "kept")
        let all = try await f.place(archive, [f.entry("", directory: true)], .replace)
        #expect(all.problems.map(\.path) == [f.entry("thing").path] && all.replaced == 0 && f.read("thing/inside") == "kept")
        let one = try await f.place(archive, [f.entry("thing")], .replace)
        #expect(one.location == nil && one.problems.count == 1, "nothing was restored, so nothing is shown")
        chmod(f.live.path + "/Same.app/Contents/x", 0o600)
        #expect(try await f.place(archive, [f.entry("Same.app", directory: true)], .replace).replaced == 1, "permissions count in a package")
    }

    @Test func resourceForksCount() async throws {
        let f = try await Fixture()
        try f.write("fork", "")
        let fork = f.live.path + "/fork/..namedfork/rsrc"
        try Data("old".utf8).write(to: URL(fileURLWithPath: fork), options: [])
        let archive = try await f.backUp()
        try Data("new".utf8).write(to: URL(fileURLWithPath: fork), options: [])
        let r = try await f.place(archive, [f.entry("fork")], .replace)
        #expect(r.problems.isEmpty && r.replaced == 1)
        #expect(f.fm.contents(atPath: fork) == Data("old".utf8))
    }

    /// Foundation writes names in decomposed form. Other programs often do not.
    @Test func composedNamesAreRestored() async throws {
        let f = try await Fixture()
        let composed = "caf\u{E9}"
        #expect(mkdir(f.live.path + "/" + composed, 0o755) == 0)
        let fd = open(f.live.path + "/" + composed + "/\u{FC}.txt", O_CREAT | O_WRONLY, 0o644)
        #expect(fd >= 0 && write(fd, "x", 1) == 1)
        close(fd)
        let archive = try await f.backUp()
        let r = try await f.engine.restore(
            entries: [f.entry(composed + "/\u{FC}.txt")], from: archive, disk: f.disk, on: f.volume, target: .originalLocation(.keepBoth))
        #expect(r.problems.isEmpty)
        #expect(f.read(composed + "/\u{FC} (backup \(RestorePlacer.stamp(archive.date))).txt") == "x")
    }

    @Test func onlyRealAttributeErrorsKeepAFile() {
        #expect(ResticItemError(path: "/a", message: "xattr.LSet /a user.x : operation not permitted").isAttributeOnly)
        #expect(!ResticItemError(path: "/xattr.h", message: "write /x/xattr.h: no space left on device").isAttributeOnly)
    }

    @Test func stoppingDuringTheCopyChangesNothing() async throws {
        let f = try await Fixture()
        try Data((0..<40_000_000).map { UInt8(truncatingIfNeeded: $0 &* 2_654_435_761 >> 13) }).write(to: f.live.appendingPathComponent("z"))
        let archive = try await f.backUp()
        let record = f.root.path + "/restoring.txt", out = f.root.appendingPathComponent("out")
        let task = Task { [engine = f.engine, disk = f.disk, volume = f.volume, e = f.entry("z")] in
            try await engine.restore(entries: [e], from: archive, disk: disk, on: volume, target: .folder(out))
        }
        // The record is written when the copy starts.
        while !f.fm.fileExists(atPath: record) { try await Task.sleep(for: .milliseconds(2)) }
        let staging = try JSONDecoder().decode([String].self, from: Data(contentsOf: URL(fileURLWithPath: record)))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!f.fm.fileExists(atPath: out.path) && !f.fm.fileExists(atPath: record) && staging.allSatisfy { !f.fm.fileExists(atPath: $0) })
    }

    @Test func missingAndUnsafeItemsAreReported() async throws {
        let f = try await Fixture()
        try f.write("a", "a")
        let archive = try await f.backUp()
        let out = f.root.appendingPathComponent("out")
        let r = try await f.engine.restore(entries: [f.entry("a"), f.entry("nope")], from: archive, disk: f.disk, on: f.volume, target: .folder(out))
        #expect(r.problems.map(\.path) == [f.entry("nope").path])
        #expect(r.location != nil)
        let mixed = try await f.engine.restore(entries: [f.entry("a"), f.entry("../x")], from: archive, disk: f.disk, on: f.volume, target: .folder(out))
        #expect(mixed.problems.map(\.path) == [f.entry("../x").path], "an unsafe item is listed, not dropped")
        #expect(!RestorePlacer.isSafe("a/../\u{301}b") && !RestorePlacer.isSafe("a/..") && !RestorePlacer.isSafe("a\0b"))
        #expect(!RestorePlacer.isSafe("a/../../etc") && !RestorePlacer.isSafe("/a") && !RestorePlacer.isSafe("a//b") && RestorePlacer.isSafe("a/..b"))
        await #expect(throws: EngineError.nothingToRestore) {
            _ = try await f.engine.restore(entries: [f.entry("../x")], from: archive, disk: f.disk, on: f.volume, target: .folder(out))
        }
    }

    @Test func stoppingChangesNothing() async throws {
        let f = try await Fixture()
        try Data(count: 1000).write(to: f.live.appendingPathComponent("z"))
        let archive = try await f.backUp()
        let out = f.root.appendingPathComponent("out")
        let task = Task { [engine = f.engine, disk = f.disk, volume = f.volume, e = f.entry("z")] in
            try await engine.restore(entries: [e], from: archive, disk: disk, on: volume, target: .folder(out)) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(!f.fm.fileExists(atPath: out.path) && !f.fm.fileExists(atPath: f.root.path + "/restoring.txt"))
    }

    @Test func nestedChoicesAreRestoredOnce() {
        let e = { (p: String) in CatalogEntry(path: p, name: (p as NSString).lastPathComponent, isDirectory: true, isSymlink: false, size: 0, modified: nil) }
        #expect(BackupEngine.withoutNested([e("a/b/c"), e("a"), e("ab"), e("x/y")]).map(\.path) == ["a", "ab", "x/y"])
        #expect(BackupEngine.withoutNested([e("/\u{301}x")]).count == 1, "ends at the top")
    }

    @Test func longNamesStayWithinTheLimit() {
        let long = String(repeating: "é", count: 125) + ".txt"
        let n = RestorePlacer.name(long, suffix: " (backup 2026-12-22 08.57) 2", keepsExtension: true)
        #expect(n.utf8.count <= 255 && n.hasSuffix(" 2.txt"))
        #expect(RestorePlacer.name(".zshrc", suffix: " 2", keepsExtension: true) == ".zshrc 2")
    }

    @Test func leftoverOfACrashIsRemoved() throws {
        let root = try tempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let record = root.appendingPathComponent("restoring.txt")
        let staging = try RestoreStaging(near: root, record: record)
        #expect(try FileManager.default.attributesOfItem(atPath: staging.url.path)[.posixPermissions] as? Int == 0o700)
        try FileManager.default.createDirectory(at: staging.url.appendingPathComponent("ro/x"), withIntermediateDirectories: true)
        chmod(staging.url.path + "/ro", 0o500)
        RestoreStaging.removeLeftovers(record: record)
        #expect(!FileManager.default.fileExists(atPath: staging.url.path) && !FileManager.default.fileExists(atPath: record.path))

        // A record that names anything else removes nothing.
        let precious = root.appendingPathComponent("precious")
        try FileManager.default.createDirectory(at: precious, withIntermediateDirectories: true)
        let away = "/Volumes/not-connected-\(UUID().uuidString)/x/\(RestoreStaging.prefix)1"
        try JSONEncoder().encode([precious.path, away]).write(to: record)
        RestoreStaging.removeLeftovers(record: record)
        #expect(FileManager.default.fileExists(atPath: precious.path))
        #expect(try JSONDecoder().decode([String].self, from: Data(contentsOf: record)) == [away], "a disk that is away keeps its entry")
    }
}

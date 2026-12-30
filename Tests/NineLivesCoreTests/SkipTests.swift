import Foundation
import Testing
import ResticKit
@testable import NineLivesCore

@Suite struct SkipTests {
    @Test func vanishedFile() throws {
        var settings = BackupSettings(sources: ["/h"])
        let path = "/h/.codex/tmp/arg0-macos/file [1]*"
        let message = "read \(path): no such file or directory"
        #expect(BackupNotes.group([message]).isEmpty)
        #expect(BackupNotes.itemPath(in: message) == path)
        #expect(BackupNotes.itemPath(in: "Other /h/file: note") == nil)
        #expect(settings.skipChoices(for: path) == [path, "/h/.codex/tmp/arg0-macos", "/h/.codex/tmp", "/h/.codex"])
        for bad in ["/", "/h", "/home/file", "/h/../x", "/h/./x", "/h//x"] {
            #expect(settings.skipChoices(for: bad).isEmpty)
        }
        settings.skipItem(path)
        settings.skipItem(path)
        #expect(settings.rules.filter { !$0.builtIn }.count == 1)
        #expect(settings.excludePatterns().contains(#"/h/.codex/tmp/arg0-macos/file \[1\]\*"#))
        settings.pathChoices["/h/.codex/tmp/keep"] = true
        #expect(settings.skipConflict(for: "/h/.codex/tmp") != nil)
    }

    @Test func verificationRotationAndPriority() {
        var disk = KnownDisk(id: "test", name: "test", mode: .repokey, diskEncrypted: false, repoFolder: "backup")
        for i in 1...100 {
            #expect(disk.nextVerificationPart == i)
            disk.verificationPart = disk.nextVerificationPart
        }
        #expect(disk.nextVerificationPart == 1)
        let files = (0..<50).map { SampledFile(path: String($0), size: 1) }
        let picks = BackupSample(snapshotID: "test", files: files).verificationFiles(count: 5)
        #expect(picks.count == 5)
        #expect(picks.starts(with: files.prefix(2)))
        #expect(Set(picks.map(\.path)).count == 5)
    }

    @Test func upgrade() {
        let marker = ExcludeRule(id: "marker:pyvenv.cfg", title: "", detail: "", kind: .marker,
                                 value: "pyvenv.cfg", category: "Python")
        let venv = ExcludeRule(id: "anywhere:.venv", title: "", detail: "", kind: .anywhere,
                               value: ".venv", category: "Python")
        var custom = venv
        custom.id = "mine"
        custom.builtIn = false
        var settings = BackupSettings(rules: [marker, venv, custom])
        settings.mergeDefaultRules()
        let once = settings.rules
        settings.mergeDefaultRules()
        #expect(settings.rules == once)
        #expect(!settings.excludeMarkers.contains("pyvenv.cfg"))
        #expect(!settings.rules.contains(venv))
        #expect(settings.rules.contains(custom))
        #expect(settings.excludePatterns().contains("lib/python*/site-packages"))
        var optedIn = BackupSettings(rules: [marker])
        optedIn.rules[0].enabled = false
        optedIn.mergeDefaultRules()
        #expect(!optedIn.excludePatterns().contains("lib/python*/site-packages"))
    }

    @Test func realBackupAndRestore() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bin = root.appendingPathComponent("Engine/target/release/nl-engine")
        guard FileManager.default.isExecutableFile(atPath: bin.path), let tool = ResticBinary.locate() else { return }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("home")
        let kept = ["Downloads/pyvenv.cfg", "Downloads/notes.txt", ".venv/mywork.py", ".codex/config.toml", "a1"]
        let skipped = ["Downloads/lib/python3.13/site-packages/pkg/lib.py", ".codex/tmp/new/item", "a[1]"]
        for name in kept + skipped {
            let item = src.appendingPathComponent(name)
            try FileManager.default.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(name.utf8).write(to: item)
        }
        var settings = BackupSettings(sources: [src.path])
        settings.skipItem(src.path + "/.codex/tmp")
        settings.skipItem(src.path + "/a[1]")
        let opts = CreateOptions(sources: settings.sources, excludePatterns: settings.excludePatterns(home: src.path),
                                 excludeIfPresent: [".nobackup"] + settings.excludeMarkers, excludeGitignored: settings.excludeGitignored, host: "test")
        let repo = ResticRepo(url: dir.appendingPathComponent("repo"), password: "test")
        let restic = Restic(binary: tool)
        try await restic.initRepository(repo)
        let engine = Engine(binary: bin)
        let downloads = src.path + "/Downloads"
        let reason = try await settings.explain(src.path + "/" + skipped[0], using: engine)
        #expect(reason?.contains("lib/python*/site-packages") == true)
        #expect(try await settings.explain(downloads, using: engine) == nil)
        #expect(try await settings.explain(src.path + "/" + skipped[1], using: engine)?.contains(".codex/tmp") == true)
        let full = try await engine.backup(repo: repo, options: opts, run: .sweep(parent: nil, force: false)) { _ in }
        let quick = try await engine.backup(repo: repo, options: opts, run: .splice(parent: full.create.archiveID,
            changes: [ChangedFolder(path: src.path, recursive: true)])) { _ in }
        let id = quick.create.archiveID
        let now = Date().addingTimeInterval(10)
        let before = try await engine.audit(repo: repo, snapshot: id, options: opts,
                                            folders: [src.path, downloads], compareBefore: now)
        #expect(before.allSatisfy { $0.differences == 0 && $0.problem == nil })
        #expect(before.last?.count == 3)
        // Simulate a missed change event and a missing important folder.
        try Data("new".utf8).write(to: src.appendingPathComponent("Downloads/lost.txt"))
        let absent = src.path + "/absent"
        settings.importantFolders = [absent]
        let after = try await engine.audit(repo: repo, snapshot: id, options: opts,
                                           folders: [downloads, absent], compareBefore: now)
        #expect(after.first?.differences == 1)
        #expect(after.first?.example == downloads + "/lost.txt")
        var coverage = FolderCoverage()
        coverage.counts[downloads] = 100
        let problems = coverage.record(after, settings: settings, comparedAt: now)
        #expect(problems.count == 3)
        #expect(!coverage.comparisonDue(at: now))
        #expect(coverage.comparisonDue(at: now.addingTimeInterval(86400)))
        try Data().write(to: src.appendingPathComponent("Downloads/.nobackup"))
        #expect(try await settings.explain(downloads, using: engine)?.contains(".nobackup") == true)
        for snapshot in [full.create.archiveID, quick.create.archiveID] {
            let dest = dir.appendingPathComponent(snapshot)
            let errors = try await restic.restore(repo: repo, snapshot: snapshot, paths: [String(src.path.dropFirst())], destination: dest, verify: true)
            #expect(errors.isEmpty)
            let copy = dest.appendingPathComponent(src.path)
            for name in kept { #expect(try Data(contentsOf: copy.appendingPathComponent(name)) == Data(name.utf8)) }
            for name in skipped { #expect(!FileManager.default.fileExists(atPath: copy.appendingPathComponent(name).path)) }
        }
    }
}

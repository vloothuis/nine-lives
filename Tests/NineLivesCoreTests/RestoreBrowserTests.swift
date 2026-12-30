import Foundation
import Testing
import ResticKit
@testable import NineLivesCore

@Suite struct RestoreBrowserTests {
    @Test func browseAndSearch() async throws {
        let project = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let bin = project.appendingPathComponent("Engine/target/release/nl-engine")
        guard FileManager.default.isExecutableFile(atPath: bin.path), let tool = ResticBinary.locate() else { return }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let src = dir.appendingPathComponent("files")
        let folder = src.appendingPathComponent("café")
        let fm = FileManager.default
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("hello".utf8).write(to: folder.appendingPathComponent("a[1].txt"))
        try Data("outside".utf8).write(to: src.appendingPathComponent("B.TXT"))
        try fm.createSymbolicLink(at: src.appendingPathComponent("link"), withDestinationURL: folder)
        let many = folder.appendingPathComponent("wide")
        try fm.createDirectory(at: many, withIntermediateDirectories: false)
        for i in 0..<310 { try Data().write(to: many.appendingPathComponent("result-\(i)")) }
        let repo = ResticRepo(url: dir.appendingPathComponent("repo"), password: "test")
        let restic = Restic(binary: tool)
        try await restic.initRepository(repo)
        let engine = Engine(binary: bin)
        let options = CreateOptions(sources: [src.path], host: "test")
        let full = try await engine.backup(repo: repo, options: options, run: .sweep(parent: nil, force: false)) { _ in }
        let first = full.create.archiveID
        try Data("new".utf8).write(to: src.appendingPathComponent("another"))
        let quick = try await engine.backup(repo: repo, options: options,
            run: .splice(parent: first, changes: [ChangedFolder(path: src.path)])) { _ in }
        let second = quick.create.archiveID
        let path = String(src.path.dropFirst())
        let wrong = RestoreBrowser(engine: engine, restic: restic, repo: repo, repositoryID: "different")
        await #expect(throws: ResticError.self) { try await wrong.archives() }
        wrong.close()
        for backend in [engine, nil] {
            let session = RestoreBrowser(engine: backend, restic: restic, repo: repo)
            defer { session.close() }
            #expect(try await session.archives().count == 2)
            let listing = try await session.read(snapshot: first, path: path)
            #expect(listing.entries.count == 3)
            #expect(listing.entries.last?.isSymlink == true)
            let child = try #require(listing.entries.first)
            #expect(child.name == "café" && child.isDirectory)
            let nested = try await session.read(snapshot: second, path: child.path)
            #expect(nested.entries.last?.size == 5)
            if backend != nil {
                let wide = try await session.read(snapshot: first, path: child.path + "/wide")
                #expect(wide.entries.count == 310)
                let capped = try await session.read(snapshot: first, path: path, query: "RESULT-")
                #expect(capped.limited && capped.entries.count == 300)
                let cancelled = Task {
                    try await session.read(snapshot: first, path: child.path, query: "a[1]") { _ in
                        withUnsafeCurrentTask { $0?.cancel() }
                    }
                }
                await #expect(throws: CancellationError.self) { try await cancelled.value }
            }
            let results = try await session.read(snapshot: first, path: child.path, query: "txt")
            #expect(results.entries.count == 2)
            if backend != nil { #expect(results.entries.first?.name == "a[1].txt") }
            #expect(try await session.read(snapshot: second, path: path).entries.count == 4)
            #expect(try await session.read(snapshot: first, path: "").entries.count == 1)
            #expect(try await session.read(snapshot: first, path: path + "/unavailable").missing)
        }
    }
}

import Foundation

public enum ResticBinary {
    /// Finds a usable restic executable. Order: explicit override, bundled copy, Homebrew.
    public static func locate(override: String? = nil, bundleResources: URL? = Bundle.main.resourceURL) -> URL? {
        var candidates: [String] = []
        if let override, !override.isEmpty { candidates.append(override) }
        if let env = ProcessInfo.processInfo.environment["NINELIVES_RESTIC"] { candidates.append(env) }
        if let res = bundleResources { candidates.append(res.appendingPathComponent("restic").path) }
        candidates += ["/opt/homebrew/bin/restic", "/usr/local/bin/restic"]
        for c in candidates {
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: c, isDirectory: &isDir), !isDir.boolValue,
               FileManager.default.isExecutableFile(atPath: c) {
                return URL(fileURLWithPath: c)
            }
        }
        return nil
    }
}

public enum ResticDate {
    /// restic prints RFC 3339 times with up to nine fractional digits.
    public static func parse(_ s: String) -> Date? {
        var text = s
        var fraction = 0.0
        if let dot = text.firstIndex(of: "."), let end = text[dot...].firstIndex(where: { $0 == "Z" || $0 == "+" || $0 == "-" }) {
            fraction = Double("0" + text[dot..<end]) ?? 0
            text.removeSubrange(dot..<end)
        }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: text).map { $0.addingTimeInterval(fraction) }
    }
}

/// Thin, typed wrapper around the restic command line.
///
/// Every call is an independent process. Callers must make sure only one operation
/// changes a repository at a time.
public final class Restic: Sendable {
    public let binary: URL
    /// restic's cache, kept apart from any restic the user runs themselves.
    public let cacheDirectory: URL?
    public let ssh: SSHOptions?

    public init(binary: URL, cacheDirectory: URL? = nil, ssh: SSHOptions? = nil) {
        self.binary = binary
        self.cacheDirectory = cacheDirectory
        self.ssh = ssh
    }

    // MARK: - Plumbing

    func environment(password: String?) -> [String: String] {
        var env: [String: String] = [
            "LANG": "en_US.UTF-8",
            "LC_ALL": "en_US.UTF-8",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": NSHomeDirectory(),
            "RESTIC_PROGRESS_FPS": "4",
        ]
        if let password { env["RESTIC_PASSWORD"] = password }
        if let cacheDirectory { env["RESTIC_CACHE_DIR"] = cacheDirectory.path }
        return env
    }

    struct Execution {
        var stdout: Data
        var exit: ResticExit
        var code: Int32
        var logs: LogCollector
    }

    /// Options that select the repository.
    private func repoArgs(_ repo: ResticRepo) -> [String] {
        var a = ["-r", repo.location, "--json"]
        if let remote = repo.remote, let ssh { a += ["-o", "sftp.command=" + ssh.sftpCommand(remote)] }
        return a
    }

    func execute(
        _ args: [String],
        repo: ResticRepo?,
        workingDirectory: URL? = nil,
        exactArguments: Bool = false,
        onMessage: (@Sendable (ResticMessage) -> Void)? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        intercept: (@Sendable (String) -> Bool)? = nil
    ) async throws -> Execution {
        if let cacheDirectory {
            try? FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        }
        let logs = LogCollector()
        let handle: @Sendable (String) -> Void = { line in
            if let intercept, intercept(line) { return }
            if let m = ResticMessage.parse(line) {
                logs.add(m)
                onMessage?(m)
            } else {
                logs.addRaw(line)
            }
        }
        var stdoutHandler: (@Sendable (String) -> Void)? = onStdoutLine
        if stdoutHandler == nil, onMessage != nil { stdoutHandler = handle }
        let fullArgs: [String] = (repo.map { repoArgs($0) } ?? []) + args
        let result = try await ProcessRunner.run(
            executable: binary,
            arguments: fullArgs,
            environment: environment(password: repo?.password),
            currentDirectory: workingDirectory,
            exactArguments: exactArguments,
            onStdoutLine: stdoutHandler,
            onStderrLine: handle
        )
        return Execution(stdout: result.stdout, exit: ResticExit(code: result.exitCode), code: result.exitCode, logs: logs)
    }

    /// Like `execute`, but throws on failure and cancellation.
    func executeChecked(
        _ args: [String],
        repo: ResticRepo?,
        workingDirectory: URL? = nil,
        onMessage: (@Sendable (ResticMessage) -> Void)? = nil,
        onStdoutLine: (@Sendable (String) -> Void)? = nil,
        intercept: (@Sendable (String) -> Bool)? = nil
    ) async throws -> Execution {
        let e = try await execute(
            args, repo: repo, workingDirectory: workingDirectory, onMessage: onMessage, onStdoutLine: onStdoutLine,
            intercept: intercept)
        switch e.exit {
        case .success, .warning: return e
        case .cancelled: throw CancellationError()
        case .failure:
            // A signal before restic is ready for it ends the process with another code.
            try Task.checkCancellation()
            throw e.logs.error(exitCode: e.code)
        }
    }

    // MARK: - SSH

    public enum SSHCheck: Equatable, Sendable {
        case ok
        case rejectedKey
        case hostKeyChanged
        case unreachable(String)
    }

    /// Opens a plain ssh connection to tell apart a wrong key, a changed host key and an unreachable server.
    public func checkSSH(host: String, port: Int, user: String) async -> SSHCheck {
        guard let ssh else { return .ok }
        let lines = LockedLines()
        do {
            let r = try await ProcessRunner.run(
                executable: URL(fileURLWithPath: "/usr/bin/ssh"),
                arguments: ssh.arguments + ["-p", String(port), "\(user)@\(host)", "--", "true"],
                environment: ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"],
                onStderrLine: { lines.add($0) })
            guard r.exitCode == 255 else { return .ok }
            let text = lines.all
            if text.localizedCaseInsensitiveContains("permission denied") { return .rejectedKey }
            if text.localizedCaseInsensitiveContains("host key verification failed")
                || text.localizedCaseInsensitiveContains("remote host identification has changed") { return .hostKeyChanged }
            return .unreachable(text.split(separator: "\n").last.map(String.init) ?? "Connection failed")
        } catch {
            return .unreachable(error.localizedDescription)
        }
    }

    /// Quotes a value for a POSIX shell.
    public static func shellQuote(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

    /// Runs a shell command on the server and returns its standard output. Throws when it exits with an error.
    @discardableResult
    public func runRemote(_ remote: SFTPLocation, _ command: String) async throws -> String {
        guard let ssh else { throw ResticError(exitCode: 1, messages: ["No SSH key is set up."]) }
        let lines = LockedLines()
        let r = try await ProcessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/ssh"),
            arguments: ssh.arguments + ["-p", String(remote.port), "\(remote.user)@\(remote.host)", "--", command],
            environment: ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin"],
            onStderrLine: { lines.add($0) })
        if r.exitCode != 0 {
            throw ResticError(exitCode: r.exitCode, rawMessages: lines.all.isEmpty ? ["The command on the server failed."] : [lines.all])
        }
        return String(decoding: r.stdout, as: UTF8.self)
    }

    /// Creates a folder on the server, including its parents.
    public func makeRemoteDirectory(_ remote: SFTPLocation) async throws {
        try await runRemote(remote, "mkdir -p -- \(Self.shellQuote(remote.path))")
    }

    // MARK: - Commands

    public func version() async throws -> String {
        let e = try await executeChecked(["version"], repo: nil)
        return String(decoding: e.stdout, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Creates a repository and returns its ID.
    @discardableResult
    public func initRepository(_ repo: ResticRepo) async throws -> String {
        if !repo.isRemote {
            try FileManager.default.createDirectory(at: repo.url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        struct Out: Decodable { var id: String }
        let e = try await executeChecked(["init"], repo: repo)
        let line = String(decoding: e.stdout, as: UTF8.self).split(separator: "\n").last.map(String.init) ?? ""
        return (try? JSONDecoder().decode(Out.self, from: Data(line.utf8)).id) ?? ""
    }

    /// True if the path looks like a restic repository.
    public func repositoryExists(at url: URL) -> Bool {
        let fm = FileManager.default
        return fm.fileExists(atPath: url.appendingPathComponent("config").path)
            && fm.fileExists(atPath: url.appendingPathComponent("keys").path)
    }

    /// The repository ID. Opening the repository also proves the password is right.
    /// Reading normally writes a lock file, which fails on a full disk; `lock: false` leaves it out.
    public func repositoryID(repo: ResticRepo, lock: Bool = true) async throws -> String {
        struct Out: Decodable { var id: String }
        let e = try await executeChecked(["cat", "config"] + (lock ? [] : ["--no-lock"]), repo: repo)
        return try JSONDecoder().decode(Out.self, from: e.stdout).id
    }

    /// Disk space the repository uses, after compression and deduplication.
    public func storedSize(repo: ResticRepo) async throws -> Int64 {
        struct Out: Decodable { var total_size: Int64 }
        let e = try await executeChecked(["stats", "--mode", "raw-data"], repo: repo)
        return try JSONDecoder().decode(Out.self, from: e.stdout).total_size
    }

    public func backup(
        repo: ResticRepo,
        options: CreateOptions,
        progress: @escaping @Sendable (CreateProgress) -> Void
    ) async throws -> CreateResult {
        // -vv makes restic report every file, which feeds the sample used later to test restores.
        // --no-scan skips restic's own walk over the sources, which only exists to size the progress bar.
        var args = ["backup", "-vv", "--no-scan", "--tag", options.tag, "--read-concurrency", String(options.readConcurrency)]
        if let host = options.host { args += ["--host", host] }
        if options.excludeCaches { args.append("--exclude-caches") }
        if options.oneFileSystem { args.append("--one-file-system") }
        for tag in options.excludeIfPresent { args += ["--exclude-if-present", tag] }
        for p in options.excludePatterns { args += ["--exclude", p] }
        // A negated pattern that comes later wins, so these paths stay in the backup.
        for p in options.includePatterns { args += ["--exclude", "!" + p] }
        args += options.sources

        let summary = SummaryBox()
        let sampler = FileSampler()
        let folders = FolderCollector()
        let e = try await executeChecked(args, repo: repo, onMessage: { m in
            switch m.message_type {
            case "status":
                progress(CreateProgress(
                    fileCount: m.files_done ?? 0,
                    originalSize: m.bytes_done ?? 0,
                    deduplicatedSize: 0,
                    fraction: nil,
                    currentPath: m.current_files?.first ?? ""))
            case "summary":
                summary.set(m)
            case "error":
                if let item = m.item { folders.addUnreadable(item) }
            default:
                break
            }
        }, intercept: { line in
            guard Self.sampleVerboseLine(line, into: sampler) else { return false }
            folders.addVerboseLine(line)
            return true
        })
        guard let s = summary.value, let id = s.snapshot_id else { throw e.logs.error(exitCode: e.code) }
        let packed = s.data_added_packed ?? s.data_added ?? 0
        return CreateResult(
            archiveID: id,
            archiveName: String(id.prefix(8)),
            stats: ArchiveStats(
                originalSize: s.total_bytes_processed ?? 0,
                compressedSize: packed,
                deduplicatedSize: packed,
                fileCount: s.total_files_processed ?? 0),
            duration: s.total_duration ?? 0,
            warnings: e.logs.collectedWarnings,
            sample: sampler.result,
            folders: folders.overflowed ? nil : folders)
    }

    /// Handles one per-file line from `backup -vv`. Returns false for lines that are not per-file reports.
    /// Most lines are only counted; the full JSON is decoded only for the line the sampler wants.
    /// Files above `maxSampleSize` and empty files are skipped, so test restores stay quick.
    static func sampleVerboseLine(_ line: String, into sampler: FileSampler, maxSampleSize: Int64 = 20_000_000) -> Bool {
        guard line.contains("\"verbose_status\"") else { return false }
        guard sampler.shouldInspect() else { return true }
        struct Line: Decodable { var action: String?; var item: String?; var data_size: Int64? }
        guard let l = try? JSONDecoder().decode(Line.self, from: Data(line.utf8)),
              ["new", "unchanged", "modified"].contains(l.action ?? ""),
              let item = l.item, !item.isEmpty, !item.hasSuffix("/"),
              let attrs = try? FileManager.default.attributesOfItem(atPath: item),
              attrs[.type] as? FileAttributeType == .typeRegular else { return true }
        // restic reports no size for unchanged files. It only calls a file unchanged when its size and
        // modification time match, so the size on disk is the size in the snapshot.
        let size = l.action == "unchanged" ? (attrs[.size] as? Int64 ?? 0) : (l.data_size ?? 0)
        guard size > 0, size <= maxSampleSize else { return true }
        sampler.keep(SampledFile(path: String(item.drop { $0 == "/" }), size: size))
        return true
    }

    /// Without repacking, prune only deletes pack files that hold no needed data. It then writes almost
    /// nothing, so it also works on a disk that is nearly full.
    private static let noRepack = ["--max-repack-size", "0"]

    /// Removes exactly these snapshots. Their data stays until `prune`.
    public func forgetOnly(repo: ResticRepo, snapshots: [String]) async throws {
        guard !snapshots.isEmpty else { return }
        _ = try await executeChecked(["forget"] + snapshots, repo: repo)
    }

    /// Deletes pack files that no snapshot needs, without writing new ones.
    public func pruneWithoutRepacking(repo: ResticRepo) async throws {
        _ = try await executeChecked(["prune"] + Self.noRepack, repo: repo)
    }

    /// The snapshots a rule would remove, judged for each host name apart. Changes nothing and takes no lock.
    public func snapshotsToForget(repo: ResticRepo, keep: [String], tag: String) async throws -> Set<String> {
        struct Group: Decodable {
            struct Snapshot: Decodable { var id: String }
            var remove: [Snapshot]?
        }
        guard !keep.isEmpty else { return [] }
        let e = try await executeChecked(
            ["forget", "--dry-run", "--no-lock", "--tag", tag, "--group-by", "host"] + keep, repo: repo)
        let line = e.stdout.split(separator: UInt8(ascii: "\n")).first.map { Data($0) } ?? Data("[]".utf8)
        let groups = try JSONDecoder().decode([Group]?.self, from: line) ?? []
        return Set(groups.flatMap { $0.remove ?? [] }.map(\.id))
    }

    /// Space that removing these snapshots and pruning without repacking would free. With no snapshots,
    /// the space taken by data that no snapshot needs. Changes nothing and takes no lock.
    public func spaceFreed(repo: ResticRepo, forgetting snapshots: [String]) async throws -> Int64 {
        struct Out: Decodable {
            struct Bytes: Decodable { var remove_total: Int64 }
            var message_type: String?
            var bytes: Bytes?
        }
        let command = snapshots.isEmpty ? ["prune"] : ["forget", "--prune"] + snapshots
        let e = try await executeChecked(command + ["--dry-run", "--no-lock"] + Self.noRepack, repo: repo)
        for line in e.stdout.split(separator: UInt8(ascii: "\n")) {
            if let o = try? JSONDecoder().decode(Out.self, from: Data(line)), o.message_type == "summary", let b = o.bytes {
                return b.remove_total
            }
        }
        throw ResticError(exitCode: 1, messages: ["restic did not say how much space can be freed."])
    }

    /// Reclaim data even if today's retention pass removed no snapshots.
    public func prune(repo: ResticRepo) async throws {
        _ = try await executeChecked(["prune"], repo: repo)
    }

    /// Removes snapshots outside the retention rules, optionally freeing their space.
    public func forget(repo: ResticRepo, retention: Retention, tag: String, prune: Bool = true) async throws {
        let keep = retention.arguments
        guard !keep.isEmpty else { return }
        _ = try await executeChecked(
            ["forget", "--tag", tag, "--group-by", "tags"] + keep + (prune ? ["--prune"] : []), repo: repo)
    }

    public func listArchives(repo: ResticRepo, tag: String? = nil, lock: Bool = true) async throws -> [ArchiveInfo] {
        let args = ["snapshots"] + (tag.map { ["--tag", $0] } ?? [])
        let e = lock
            ? try await withoutLockIfNeeded { try await self.executeChecked(args + $0, repo: repo) }
            : try await executeChecked(args + ["--no-lock"], repo: repo)
        struct S: Decodable { var id: String; var short_id: String?; var time: String; var hostname: String? }
        let out = try JSONDecoder().decode([S]?.self, from: e.stdout) ?? []
        return out.compactMap { s in
            ResticDate.parse(s.time).map { ArchiveInfo(id: s.id, name: s.short_id ?? String(s.id.prefix(8)), date: $0, host: s.hostname) }
        }.sorted { $0.date > $1.date }
    }

    /// Streams every item in a snapshot.
    public func listItems(
        repo: ResticRepo,
        snapshot: String,
        folder: String? = nil,
        handler: @escaping @Sendable (ArchiveItem) -> Void
    ) async throws {
        struct Line: Decodable {
            var struct_type: String?
            var type: String?
            var path: String?
            var size: Int64?
            var mtime: String?
        }
        let decoder = JSONDecoder()
        let onLine: @Sendable (String) -> Void = { text in
            guard let l = try? decoder.decode(Line.self, from: Data(text.utf8)),
                  l.struct_type == "node", let path = l.path else { return }
            let type: ArchiveItemType = switch l.type {
            case "file": .file
            case "dir": .directory
            case "symlink": .symlink
            default: .other
            }
            handler(ArchiveItem(
                path: String(path.drop { $0 == "/" }), type: type, size: l.size ?? 0,
                modified: l.mtime.flatMap(ResticDate.parse)))
        }
        let filter = folder.map { ["/" + $0] } ?? []
        _ = try await withoutLockIfNeeded { try await self.executeChecked(["ls", snapshot] + filter + $0, repo: repo, onStdoutLine: onLine) }
    }

    /// Escapes the characters that `--include` treats as a pattern, so a path only matches itself.
    static func escapePattern(_ path: String) -> String {
        // By scalar: a pattern character with a combining mark is one `Character`.
        path.unicodeScalars.reduce(into: "") { out, c in
            if "\\*?[".unicodeScalars.contains(c) { out.unicodeScalars.append("\\") }
            out.unicodeScalars.append(c)
        }
    }

    private func restoreArguments(_ snapshot: String, _ paths: [String], _ destination: URL) -> [String] {
        ["restore", snapshot, "--target", destination.path] + paths.flatMap { ["--include", "/" + Self.escapePattern($0)] }
    }

    /// The size of `paths` in a snapshot, without the items that cannot be read. Writes nothing.
    public func restoreSize(repo: ResticRepo, snapshot: String, paths: [String]) async throws -> Int64 {
        let summary = SummaryBox()
        // restic leaves out files that are already at the destination, so it must not exist.
        let nowhere = URL(fileURLWithPath: "/nine-lives-\(UUID().uuidString)")
        _ = try await itemErrors(restoreArguments(snapshot, paths, nowhere) + ["--dry-run", "--no-lock"], repo: repo) {
            if $0.message_type == "summary" { summary.set($0) }
        }
        return summary.value?.total_bytes ?? 0
    }

    /// Restores `paths` (snapshot paths without a leading slash) below `destination`, keeping their full paths.
    /// Returns the items that could not be restored completely. restic leaves such files behind with the
    /// right size but wrong content. Throws when the restore as a whole failed.
    public func restore(
        repo: ResticRepo,
        snapshot: String,
        paths: [String],
        destination: URL,
        verify: Bool = false,
        progress: @escaping @Sendable (_ done: Int64, _ total: Int64) -> Void = { _, _ in }
    ) async throws -> [ResticItemError] {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        return try await withoutLockIfNeeded { extra in
            try await self.itemErrors(self.restoreArguments(snapshot, paths, destination) + (verify ? ["--verify"] : []) + extra, repo: repo) { m in
                if m.message_type == "status", let done = m.bytes_restored, let total = m.total_bytes { progress(done, total) }
            }
        }
    }

    /// Runs a restore command. Returns the items that failed, and throws when anything else went wrong.
    private func itemErrors(
        _ args: [String], repo: ResticRepo, onMessage: @escaping @Sendable (ResticMessage) -> Void
    ) async throws -> [ResticItemError] {
        let failed = ItemErrors()
        let e = try await execute(args, repo: repo, exactArguments: true, onMessage: { m in
            if m.message_type == "error" { failed.add(m) }
            onMessage(m)
        })
        switch e.exit {
        case .success, .warning: return failed.items
        case .cancelled: throw CancellationError()
        case .failure:
            // A signal before restic is ready for it ends the process with another code.
            try Task.checkCancellation()
            let error = e.logs.error(exitCode: e.code)
            // restic goes on after an item fails and ends with "There were N errors".
            guard e.code == 1, !failed.items.isEmpty, !failed.hasOther,
                  error.messages.allSatisfy({ $0.contains("There were ") && $0.contains(" errors") }) else { throw error }
            return failed.items
        }
    }

    /// Runs a command that only reads. When its lock file cannot be written, as on a full or read-only disk,
    /// runs it again without one.
    private func withoutLockIfNeeded<T>(_ run: (_ extra: [String]) async throws -> T) async throws -> T {
        do { return try await run([]) } catch let e as ResticError where e.isLockUnwritable {
            return try await run(["--no-lock"])
        }
    }

    /// Checks repository consistency and reads a share of the stored data, for example `"1%"`.
    public func check(repo: ResticRepo, readDataSubset: String? = nil) async throws -> CheckResult {
        var args = ["check"]
        if let readDataSubset { args.append("--read-data-subset=" + readDataSubset) }
        let arguments = args
        // A read-only or full disk cannot hold a lock, but it can be checked.
        return try await withoutLockIfNeeded { try await self.runCheck(arguments + $0, repo: repo) }
    }

    private func runCheck(_ args: [String], repo: ResticRepo) async throws -> CheckResult {
        let e = try await execute(args, repo: repo)
        switch e.exit {
        case .success: return CheckResult(passed: true, messages: [])
        case .warning: return CheckResult(passed: true, messages: e.logs.collectedWarnings)
        case .cancelled: throw CancellationError()
        case .failure:
            let err = e.logs.error(exitCode: e.code)
            if err.isLockProblem || err.isLockUnwritable || err.isOutOfSpace || err.isWrongPassphrase || err.isConnectionProblem || err.isConnectionLost { throw err }
            return CheckResult(passed: false, messages: err.messages)
        }
    }

    /// Removes stale locks left by a process that was killed.
    public func unlock(repo: ResticRepo) async throws {
        _ = try await executeChecked(["unlock"], repo: repo)
    }
}

final class SummaryBox: @unchecked Sendable {
    private let lock = NSLock()
    private var m: ResticMessage?
    func set(_ v: ResticMessage) { lock.lock(); m = v; lock.unlock() }
    var value: ResticMessage? { lock.lock(); defer { lock.unlock() }; return m }
}

/// Collects the items restic reports as failed.
final class ItemErrors: @unchecked Sendable {
    private let lock = NSLock()
    private var list: [ResticItemError] = []
    private var other = false

    func add(_ m: ResticMessage) {
        lock.withLock {
            if let item = m.item, item.hasPrefix("/") {
                list.append(ResticItemError(path: item, message: m.error?.message ?? m.message ?? "Unknown problem"))
            } else {
                other = true
            }
        }
    }

    var items: [ResticItemError] { lock.withLock { list } }
    /// An error that names no item.
    var hasOther: Bool { lock.withLock { other } }
}

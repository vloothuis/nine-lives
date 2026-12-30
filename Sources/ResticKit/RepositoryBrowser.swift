import Foundation

/// A read-only nl-engine process per open repository. Requests are serialized. Cancelling an
/// in-flight read interrupts even a blocked SFTP operation; the next request can reconnect.
public final class RepositoryBrowser: @unchecked Sendable {
    public struct Batch: Decodable, Sendable {
        public struct Entry: Decodable, Sendable {
            public let path: String
            public let directory: Bool
            public let link: Bool
            public let size: Int64
            public let modified: Int64?
        }
        struct Snapshot: Decodable, Sendable {
            let id: String
            let host: String
            let millis: Int64
        }
        let snapshots: [Snapshot]?
        let type: String
        let message: String?
        public let entries: [Entry]?
        public let scanned: Int?
        public let limited: Bool?
        public var missing: Bool { type == "missing" }
    }

    private let queue = DispatchQueue(label: "org.ninelives.browse", qos: .userInitiated)
    private let engine: Engine
    private let repo: ResticRepo
    private let tag: String
    private let repositoryID: String?
    private let lock = NSLock()
    private var child: Process?
    private final class Request: @unchecked Sendable { var cancelled = false } // guarded by lock
    private var active: Request?
    private var closed = false

    public init(engine: Engine, repo: ResticRepo, tag: String, repositoryID: String?) {
        self.tag = tag
        self.repositoryID = repositoryID
        self.engine = engine
        self.repo = repo
    }

    deinit { close() }

    public func close() {
        lock.withLock {
            closed = true
            stop()
        }
    }

    private func stop() {
        if let child, child.isRunning { child.terminate() }
        child = nil
    }

    private func start() throws -> Process {
        if let child, child.isRunning { return child }
        let process = Process()
        process.executableURL = engine.binary
        process.arguments = ["browse", "--tag", tag] + engine.repoArguments(repo)
            + (engine.cacheDirectory.map { ["--cache-dir", $0.path] } ?? [])
        if let repositoryID { process.arguments?.append(contentsOf: ["--repository-id", repositoryID]) }
        process.environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
                               "LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8", "NL_ENGINE_PASSWORD": repo.password]
        let input = Pipe()
        // A server can close an idle connection just before the next request.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        process.standardInput = input
        process.standardOutput = Pipe()
        process.standardError = FileHandle.nullDevice
        try process.run()
        child = process
        return process
    }

    public func archives() async throws -> [ArchiveInfo] {
        var result: [ArchiveInfo]?
        for try await batch in read(snapshot: "", path: "") {
            result = batch.snapshots?.map {
                ArchiveInfo(id: $0.id, name: String($0.id.prefix(8)),
                            date: Date(timeIntervalSince1970: Double($0.millis) / 1000), host: $0.host)
            }
        }
        try Task.checkCancellation()
        guard let result else { throw ResticError(exitCode: 1, messages: ["Could not list backups."]) }
        return result.sorted { $0.date > $1.date }
    }

    public func read(snapshot: String, path: String, query: String = "") -> AsyncThrowingStream<Batch, Error> {
        AsyncThrowingStream { stream in
            let id = Request()
            stream.onTermination = { [weak self] reason in
                guard case .cancelled = reason, let self else { return }
                self.lock.withLock {
                    id.cancelled = true
                    if self.active === id { self.stop() }
                }
            }
            queue.async { [self] in
                do {
                    let process = try lock.withLock {
                        guard !closed, !id.cancelled else { throw CancellationError() }
                        active = id
                        return try start()
                    }
                    try request(process, snapshot: snapshot, path: path, query: query, stream: stream)
                    lock.withLock { active = nil }
                    stream.finish()
                } catch {
                    lock.withLock { if active === id { active = nil; stop() } }
                    stream.finish(throwing: error)
                }
            }
        }
    }

    private func request(_ process: Process, snapshot: String, path: String, query: String,
                         stream: AsyncThrowingStream<Batch, Error>.Continuation) throws {
        let input = (process.standardInput as! Pipe).fileHandleForWriting
        let output = (process.standardOutput as! Pipe).fileHandleForReading
        var line = try JSONEncoder().encode(["snapshot": snapshot, "path": path,
                                             "query": query.precomposedStringWithCanonicalMapping,
                                             "alternate": query.decomposedStringWithCanonicalMapping])
        line.append(10)
        try input.write(contentsOf: line)
        let decoder = JSONDecoder()
        var buffer = Data()
        while true {
            let chunk = output.availableData
            if chunk.isEmpty { break }
            buffer.append(chunk)
            while let end = buffer.firstIndex(of: 10) {
                let batch = try decoder.decode(Batch.self, from: buffer[..<end])
                buffer.removeSubrange(...end)
                switch batch.type {
                case "done", "missing":
                    stream.yield(batch)
                    return
                case "batch": stream.yield(batch)
                case "failure": throw ResticError(exitCode: 1, messages: [batch.message ?? "Cannot read this folder."])
                default: continue
                }
            }
        }
        throw ResticError(exitCode: 1, messages: ["The backup connection closed. Refresh to reconnect."])
    }
}

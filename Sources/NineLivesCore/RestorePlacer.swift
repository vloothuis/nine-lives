import Foundation
import ResticKit

public enum RestoreConflict: Sendable, Equatable {
    /// Leaves the current item alone and gives the restored one another name.
    case keepBoth
    /// Moves current files that differ to the Trash. Files that are not in the backup stay, except inside a package.
    case replace
}

public enum RestoreTarget: Sendable {
    /// Put restored items in a new folder inside this directory.
    case folder(URL)
    /// Put items back where they came from.
    case originalLocation(RestoreConflict)
}

public struct RestoreProblem: Sendable, Equatable {
    /// Path without a leading slash, as in the backup.
    public var path: String
    public var reason: String
}

public struct RestoreResult: Sendable, Equatable {
    /// What to show in Finder. Nil when nothing was restored.
    public var location: URL?
    public var problems: [RestoreProblem] = []
    /// How many current files or packages were moved aside.
    public var replaced = 0
    /// Folders with replaced files that could not be moved to the Trash.
    public var replacedLeft: [URL] = []
}

/// How the latest restore ended.
public enum RestoreOutcome: Sendable, Equatable {
    case finished(RestoreResult)
    case failed(String)
}

public struct RestoreProgress: Sendable, Equatable {
    public var bytesDone: Int64 = 0
    public var bytesTotal: Int64 = 0
    /// Items are moving into place. This part is not stopped halfway.
    public var placing = false

    public init() {}
    public var fraction: Double? { bytesTotal > 0 && !placing ? min(Double(bytesDone) / Double(bytesTotal), 1) : nil }
}

/// Moves items from the staging folder to where they belong. It never overwrites: a current file is moved
/// aside first. Symbolic links at or below a restored item are never followed.
final class RestorePlacer {
    let staging: URL
    let archiveDate: Date
    /// Where replaced files of the startup disk go, below this folder.
    var home = FileManager.default.homeDirectoryForCurrentUser
    var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }

    private(set) var result = RestoreResult()
    /// Original permissions of staged folders that were made writable.
    private var modes: [(path: String, mode: mode_t)] = []
    /// Items whose content could not be restored completely.
    private var damaged: [String] = []
    private var asideFolders: [dev_t: URL] = [:]
    private let fm = FileManager.default

    init(staging: URL, archiveDate: Date) {
        self.staging = staging
        self.archiveDate = archiveDate
    }

    // MARK: - Preparing

    /// A path from a backup must not lead out of the staging folder.
    static func isSafe(_ path: String) -> Bool {
        // By byte: a slash with a combining mark is one `Character`, but still a slash to the file system.
        let parts = path.utf8.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false)
        return !path.utf8.contains(0) && parts.allSatisfy { p in !p.isEmpty && !p.elementsEqual(".".utf8) && !p.elementsEqual("..".utf8) }
    }

    /// Makes staged folders writable, and leaves out files that restic could not restore completely.
    func prepare(failed: [ResticItemError]) {
        unlock(staging.path)
        var linked = Set<FileID>()
        for f in failed {
            let path = String(f.path.drop { $0 == "/" })
            // restic reports each damaged part of a file.
            if !result.problems.contains(where: { $0.path == path }) {
                result.problems.append(RestoreProblem(path: path, reason: f.message))
            }
            // A folder with a problem still holds good files. Attributes such as tags do not affect the content.
            guard !f.isAttributeOnly, Self.isSafe(path) else { continue }
            damaged.append(path)
            let staged = staging.path + "/" + path
            if let s = Self.info(staged), !s.isFolder {
                if s.st_nlink > 1 { linked.insert(FileID(s)) }
                unlink(staged)
            }
        }
        if !linked.isEmpty { leaveOut(linked) }
    }

    private struct FileID: Hashable {
        let dev: dev_t, ino: ino_t
        init(_ s: stat) { dev = s.st_dev; ino = s.st_ino }
    }

    /// Leaves out the other names of damaged files. restic names only one of the hard links to a file.
    private func leaveOut(_ files: Set<FileID>) {
        forEachItem(in: staging.path) { path, s in
            guard s.isFile, files.contains(FileID(s)) else { return }
            unlink(path)
            let item = String(path.dropFirst(staging.path.count + 1))
            damaged.append(item)
            result.problems.append(RestoreProblem(path: item, reason: "It is the same file as another damaged item."))
        }
    }

    private func forEachItem(in root: String, _ work: (String, stat) -> Void) {
        var stack = [root]
        while let dir = stack.popLast() {
            autoreleasepool {
                for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
                    let child = dir + "/" + name
                    guard let s = Self.info(child) else { continue }
                    if s.isFolder { stack.append(child) }
                    work(child, s)
                }
            }
        }
    }

    /// True when `path` or something in it is damaged.
    private func hasDamage(_ path: String) -> Bool { damaged.contains { Self.damageMatches($0, item: path) } }

    static func damageMatches(_ damaged: String, item: String) -> Bool {
        // HFS+ lists accented names in another form than the backup may have.
        let d = damaged.precomposedStringWithCanonicalMapping, item = item.precomposedStringWithCanonicalMapping
        return d.utf8.elementsEqual(item.utf8) || d.utf8.starts(with: (item + "/").utf8)
    }

    private func unlock(_ root: String) {
        var stack = [root]
        while let dir = stack.popLast() {
            autoreleasepool {
                guard let s = Self.info(dir), s.isFolder else { return }
                if s.st_mode & 0o700 != 0o700 {
                    modes.append((dir, s.st_mode & 0o7777))
                    chmod(dir, (s.st_mode & 0o7777) | 0o700)
                }
                for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] {
                    let child = dir + "/" + name
                    if Self.info(child)?.isFolder == true { stack.append(child) }
                }
            }
        }
    }

    // MARK: - Placing

    /// Puts an item in a folder, under another name when its own is taken.
    func place(_ entry: CatalogEntry, in folder: URL) {
        guard let source = stagedPath(entry) else { return }
        attempt(entry.path) {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            _ = try moveToFreeName(source, folder: folder.path, name: entry.name, suffix: "")
            result.location = folder
        }
    }

    func placeKeepingBoth(_ entry: CatalogEntry) {
        guard let source = stagedPath(entry) else { return }
        let dest = entry.originalPath, folder = (dest as NSString).deletingLastPathComponent
        attempt(entry.path) {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true)
            var placed = dest
            if Self.exists(dest) {
                placed = try moveToFreeName(source, folder: folder, name: entry.name, suffix: " (backup \(Self.stamp(archiveDate)))")
            } else {
                try move(source, to: dest)
            }
            result.location = result.location ?? URL(fileURLWithPath: placed)
        }
    }

    func placeReplacing(_ entry: CatalogEntry) {
        guard let source = stagedPath(entry) else { return }
        let dest = entry.originalPath
        attempt(entry.path) {
            try fm.createDirectory(atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            if merge(source, into: dest, path: entry.path) { result.location = result.location ?? URL(fileURLWithPath: dest) }
        }
    }

    /// Moves the folders with replaced files to the Trash. Call once, after placing.
    func finish() {
        for folder in asideFolders.values {
            do { try trash(folder) } catch { result.replacedLeft.append(folder) }
        }
        asideFolders = [:]
    }

    private func stagedPath(_ entry: CatalogEntry) -> String? {
        guard Self.isSafe(entry.path) else {
            result.problems.append(RestoreProblem(path: entry.path, reason: "The name is not valid."))
            return nil
        }
        let p = staging.path + "/" + entry.path
        if Self.exists(p) { return p }
        if !result.problems.contains(where: { $0.path == entry.path }) {
            result.problems.append(RestoreProblem(path: entry.path, reason: "The item could not be read from the backup."))
        }
        return nil
    }

    @discardableResult
    private func attempt(_ path: String, _ work: () throws -> Void) -> Bool {
        do {
            try work()
            return true
        } catch {
            result.problems.append(RestoreProblem(path: path, reason: Self.reason(error)))
            return false
        }
    }

    /// Returns whether anything of the item is now as it was in the backup.
    private func merge(_ source: String, into dest: String, path: String) -> Bool {
        guard let from = Self.info(source) else { return false }
        guard let to = Self.info(dest) else {
            return attempt(path) { try move(source, to: dest) }
        }
        let package = (from.isFolder && Self.isPackage(source)) || (to.isFolder && Self.isPackage(dest))
        if from.isFolder, to.isFolder, !package {
            let names: [String]
            do { names = try fm.contentsOfDirectory(atPath: source).sorted() } catch {
                result.problems.append(RestoreProblem(path: path, reason: Self.reason(error)))
                return false
            }
            var placed = names.isEmpty
            for name in names where merge(source + "/" + name, into: dest + "/" + name, path: path + "/" + name) { placed = true }
            return placed
        }
        if to.isFolder, !from.isFolder {
            result.problems.append(RestoreProblem(path: path, reason: "There is a folder with this name now. It was left alone."))
            return false
        }
        if package, hasDamage(path) {
            result.problems.append(RestoreProblem(path: path, reason: "Parts of it are damaged in the backup. The current one was left alone."))
            return false
        }
        if isSame(source, from, dest, to) { return true }
        var aside: [(original: String, moved: String)] = []
        do {
            aside.append((dest, try moveAside(dest)))
            if from.isFile {
                for log in Self.databaseLogs(of: dest) where !Self.exists(source + log.dropFirst(dest.count)) {
                    aside.append((log, try moveAside(log)))
                }
            }
            try move(source, to: dest)
            result.replaced += 1
            return true
        } catch {
            result.problems.append(RestoreProblem(path: path, reason: Self.reason(error)))
            for a in aside {
                do { try Self.rename(a.moved, a.original) } catch {
                    let folder = asideFolders.values.first { a.moved.hasPrefix($0.path + "/") }?.lastPathComponent ?? ""
                    result.problems.append(RestoreProblem(
                        path: String(a.original.drop { $0 == "/" }),
                        reason: "The current file could not be put back. Look for it in the folder “\(folder)”, which can be in the Trash."))
                }
            }
            return false
        }
    }

    /// SQLite would apply a newer log to an older database. Only files that are such logs are returned, because
    /// other files can have these names too.
    static func databaseLogs(of path: String) -> [String] {
        func starts(_ file: String, with magic: [[UInt8]]) -> Bool {
            guard info(file)?.isFile == true, let h = FileHandle(forReadingAtPath: file) else { return false }
            defer { try? h.close() }
            let head = (try? h.read(upToCount: 4)) ?? Data()
            return magic.contains { head.elementsEqual($0) }
        }
        var logs: [String] = []
        if starts(path + "-wal", with: [[0x37, 0x7F, 0x06, 0x82], [0x37, 0x7F, 0x06, 0x83]]) {
            logs.append(path + "-wal")
            if exists(path + "-shm") { logs.append(path + "-shm") }
        }
        if starts(path + "-journal", with: [[0xD9, 0xD5, 0x05, 0xF9]]) { logs.append(path + "-journal") }
        return logs
    }

    private func isSame(_ a: String, _ x: stat, _ b: String, _ y: stat) -> Bool {
        if x.isFile, y.isFile {
            return x.st_size == y.st_size && Self.sameFork(a, b) && fm.contentsEqual(atPath: a, andPath: b)
        }
        if x.isLink, y.isLink {
            let t = try? fm.destinationOfSymbolicLink(atPath: a)
            return t != nil && t == (try? fm.destinationOfSymbolicLink(atPath: b))
        }
        // Only packages get here.
        guard x.isFolder, y.isFolder, fm.contentsEqual(atPath: a, andPath: b) else { return false }
        // An app without the right permissions does not start. `contentsEqual` does not look at them.
        var same = true
        forEachItem(in: a) { path, s in
            guard same, s.isFile else { return }
            let other = b + path.dropFirst(a.count)
            same = Self.info(other)?.st_mode == s.st_mode && Self.sameFork(path, other)
        }
        return same
    }

    /// Compares resource forks, which are not part of a file's size or of what `contentsEqual` compares.
    private static func sameFork(_ a: String, _ b: String) -> Bool {
        let a = a + "/..namedfork/rsrc", b = b + "/..namedfork/rsrc"
        let size = info(a)?.st_size ?? 0
        return size == info(b)?.st_size ?? 0 && (size == 0 || FileManager.default.contentsEqual(atPath: a, andPath: b))
    }

    /// Moves a current item to the folder for replaced files on the same volume, with its full path.
    private func moveAside(_ path: String) throws -> String {
        let parent = (path as NSString).deletingLastPathComponent
        var s = stat()
        guard stat(parent, &s) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let root: URL
        if let known = asideFolders[s.st_dev] {
            root = known
        } else {
            var base = home
            if let h = Self.followed(home.path), h.st_dev != s.st_dev {
                let volume = try URL(fileURLWithPath: parent).resourceValues(forKeys: [.volumeURLKey]).volume
                guard let volume else { throw CocoaError(.fileWriteUnknown) }
                base = volume
            }
            let name = "Replaced by Nine Lives \(Self.stamp(Date()))"
            var folder = base.appendingPathComponent(name, isDirectory: true), n = 2
            while Self.exists(folder.path) {
                folder = base.appendingPathComponent("\(name) \(n)", isDirectory: true)
                n += 1
            }
            try fm.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            asideFolders[s.st_dev] = folder
            root = folder
        }
        let dest = root.path + path
        try fm.createDirectory(atPath: (dest as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try Self.rename(path, dest)
        return dest
    }

    // MARK: - Moving

    private func moveToFreeName(_ source: String, folder: String, name: String, suffix: String) throws -> String {
        let keepsExtension = Self.info(source)?.isFolder != true || Self.isPackage(source)
        for n in 1...10_000 {
            let candidate = folder + "/" + Self.name(name, suffix: suffix + (n > 1 ? " \(n)" : ""), keepsExtension: keepsExtension)
            if Self.exists(candidate) { continue }
            do {
                try move(source, to: candidate)
                return candidate
            } catch let e as POSIXError where e.code == .EEXIST { continue }
        }
        throw POSIXError(.EEXIST)
    }

    /// Adds a suffix before the extension and keeps the name within the 255 bytes a file name may have.
    static func name(_ name: String, suffix: String, keepsExtension: Bool) -> String {
        guard !suffix.isEmpty else { return name }
        let ext = keepsExtension ? (name as NSString).pathExtension : ""
        var stem = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        let tail = suffix + (ext.isEmpty ? "" : "." + ext)
        while stem.utf8.count + tail.utf8.count > 255, !stem.isEmpty { stem.removeLast() }
        return stem + tail
    }

    /// Moves a staged item and gives its folders their own permissions back.
    private func move(_ source: String, to dest: String) throws {
        try Self.rename(source, dest)
        for m in modes.reversed() where m.path == source || m.path.utf8.starts(with: (source + "/").utf8) {
            chmod(dest + m.path.dropFirst(source.count), m.mode)
        }
    }

    /// Renames without ever replacing an existing item.
    static func rename(_ source: String, _ dest: String) throws {
        if renamex_np(source, dest, UInt32(RENAME_EXCL)) == 0 { return }
        switch errno {
        case ENOTSUP, EINVAL:
            // ExFAT has no exclusive rename.
            guard !exists(dest) else { throw POSIXError(.EEXIST) }
            guard Foundation.rename(source, dest) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        case EXDEV:
            // Copies under a temporary name, so a half copied item never has the real name.
            let partial = (dest as NSString).deletingLastPathComponent + "/.nine-lives-\(UUID().uuidString)"
            do {
                try FileManager.default.copyItem(atPath: source, toPath: partial)
                try rename(partial, dest)
            } catch {
                try? FileManager.default.removeItem(atPath: partial)
                throw error
            }
            try? FileManager.default.removeItem(atPath: source)
        case let e:
            throw POSIXError(POSIXErrorCode(rawValue: e) ?? .EIO)
        }
    }

    // MARK: - Looking at files

    /// Information about the item itself; a link is not followed.
    static func info(_ path: String) -> stat? {
        var s = stat()
        return lstat(path, &s) == 0 ? s : nil
    }

    private static func followed(_ path: String) -> stat? {
        var s = stat()
        return stat(path, &s) == 0 ? s : nil
    }

    /// True unless the name is certainly free.
    static func exists(_ path: String) -> Bool {
        var s = stat()
        let found = lstat(path, &s) == 0, e = errno
        return found || e != ENOENT
    }

    static func isPackage(_ path: String) -> Bool {
        (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.isPackageKey]).isPackage) == true
    }

    static func stamp(_ date: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm"
        return f.string(from: date)
    }

    static func reason(_ error: Error) -> String {
        guard let e = error as? POSIXError else { return error.localizedDescription }
        switch e.code {
        case .EPERM: return "The current item is locked or protected."
        case .EACCES: return "Nine Lives may not change this folder."
        case .EROFS: return "The disk is read-only."
        case .ENOSPC: return "The disk is full."
        default: return String(cString: strerror(e.code.rawValue))
        }
    }
}

private extension stat {
    var isFolder: Bool { st_mode & S_IFMT == S_IFDIR }
    var isFile: Bool { st_mode & S_IFMT == S_IFREG }
    var isLink: Bool { st_mode & S_IFMT == S_IFLNK }
}

/// The temporary folder of a restore. Its path is written down, so the next launch can remove it after a crash.
/// The record is a JSON list, because the disk of an earlier restore may not be connected now.
struct RestoreStaging {
    static let prefix = "nine-lives-restore-"
    let url: URL
    private let record: URL?

    /// Makes the folder on the volume of `destination`, readable for this user only.
    init(near destination: URL, record: URL?) throws {
        let fm = FileManager.default
        let holder = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: destination, create: true)
        url = holder.appendingPathComponent(Self.prefix + UUID().uuidString, isDirectory: true)
        self.record = record
        if let record { Self.write(Self.read(record) + [url.path], to: record) }
        try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    }

    func remove() {
        Self.remove(url)
        if let record, !FileManager.default.fileExists(atPath: url.path) {
            Self.write(Self.read(record).filter { $0 != url.path }, to: record)
        }
    }

    private static func read(_ record: URL) -> [String] {
        (try? JSONDecoder().decode([String].self, from: Data(contentsOf: record))) ?? []
    }

    private static func write(_ paths: [String], to record: URL) {
        if paths.isEmpty { try? FileManager.default.removeItem(at: record) } else {
            try? JSONEncoder().encode(paths).write(to: record, options: .atomic)
        }
    }

    private static func remove(_ url: URL) {
        let fm = FileManager.default
        if (try? fm.removeItem(at: url)) == nil {
            // Read-only folders from the backup stop the removal.
            let p = RestorePlacer(staging: url, archiveDate: Date())
            p.prepare(failed: [])
            try? fm.removeItem(at: url)
        }
        rmdir(url.deletingLastPathComponent().path)
    }

    /// Removes the folders of restores that were cut off. Keeps those on disks that are not connected in the record.
    static func removeLeftovers(record: URL) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: record.path) else { return }
        write(read(record).filter { path in
            let url = URL(fileURLWithPath: path)
            guard path.hasPrefix("/"), url.lastPathComponent.hasPrefix(prefix), !url.pathComponents.contains("..") else { return false }
            if fm.fileExists(atPath: path) {
                remove(url)
                return fm.fileExists(atPath: path)
            }
            return path.hasPrefix("/Volumes/") && !fm.fileExists(atPath: url.pathComponents.prefix(3).joined(separator: "/"))
        }, to: record)
    }
}

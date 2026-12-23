import Foundation
import ResticKit

/// The known causes of a failed backup or check. Raw values are stored in the state file.
public enum BackupProblem: String, Sendable, CaseIterable {
    case hostKeyChanged, keyRejected, sftpMissing, passphrase, repositoryMissing, repositoryChanged
    case diskReadOnly, noSources, macFull, locationFull, accessDenied, connectionLost

    /// Nil for errors without a known cause. A full disk is left out: only the coordinator knows which disk is full.
    public init?(_ error: Error) {
        switch error {
        case EngineError.hostKeyChanged: self = .hostKeyChanged
        case EngineError.serverRejectedKey: self = .keyRejected
        case EngineError.missingPassphrase: self = .passphrase
        case EngineError.repositoryMissing: self = .repositoryMissing
        case EngineError.repositoryChanged: self = .repositoryChanged
        case EngineError.diskReadOnly: self = .diskReadOnly
        case EngineError.noSources: self = .noSources
        case EngineError.serverUnreachable: self = .connectionLost
        case let e as ResticError:
            if e.isHostKeyProblem { self = .hostKeyChanged }
            else if e.isAuthenticationFailure { self = .keyRejected }
            else if e.isSFTPMissing { self = .sftpMissing }
            else if e.isWrongPassphrase { self = .passphrase }
            else if e.isRepositoryMissing { self = .repositoryMissing }
            else if e.isConnectionLost { self = .connectionLost }
            else if e.isAccessDenied { self = .accessDenied }
            else { return nil }
        default: return nil
        }
    }

    /// The user has to fix this; trying again does not help. A full location has its own notice.
    var needsUser: Bool {
        switch self {
        case .locationFull, .accessDenied, .connectionLost: false
        default: true
        }
    }

    /// The problem is on this Mac, so it matters without the disk too.
    var isAboutMac: Bool { self == .noSources || self == .macFull }
}

extension BackupRecord {
    /// The stored failure details as an error, to classify failures of older versions.
    private var storedError: ResticError? {
        outcome == .failed ? details.map { ResticError(exitCode: 1, messages: [$0]) } : nil
    }

    public var knownProblem: BackupProblem? {
        if let problem { return BackupProblem(rawValue: problem) }
        return storedError.flatMap { BackupProblem($0) }
    }

    /// What went wrong, in a sentence. Older versions stored some failures with a text that said too little.
    public var failureText: String {
        let text = messages.first ?? "The backup failed."
        guard problem == nil, let e = storedError else { return text }
        if text.hasPrefix("restic reported an error (code") || e.isHostKeyProblem { return e.summary }
        return text
    }
}

/// Something the user has to do. It goes away when the problem is solved.
public struct Notice: Identifiable, Equatable, Sendable {
    /// In order of seriousness.
    public enum Kind: Int, Sendable {
        case engineMissing, hostKeyChanged, checkFailed, needsFix, diskFull, noRecentBackup
        case fullDiskAccess, keepsFailing, interrupted, lastBackupFailed
    }

    public enum Action: Equatable, Sendable {
        case openSettings, openFullDiskAccess
        case showDisk(String), freeSpace(String), backUp(String)
    }

    public var kind: Kind
    public var title: String
    public var text: String?
    public var action: Action?
    public var diskID: String?

    public var id: String { "\(kind.rawValue)-\(diskID ?? "")" }

    /// The backups themselves may be unsafe.
    public var isSevere: Bool { kind.rawValue <= Kind.checkFailed.rawValue }

    /// Failures in a row before a problem without a known cause needs the user.
    static let failuresBeforeNotice = 3

    struct Input {
        var now: Date
        var disks: [KnownDisk]
        /// Newest first.
        var history: [BackupRecord]
        var connected: Set<String> = []
        var full: Set<String> = []
        /// Servers that keep dropping the connection.
        var interrupted: Set<String> = []
        var engineMissing = false
        var fullDiskAccessLost = false
        var backingUp = false
        /// Scheduled backups are on.
        var scheduled = true
        var remindAfterDays = 7
    }

    static func list(_ i: Input) -> [Notice] {
        var out: [Notice] = []
        if i.engineMissing {
            out.append(Notice(kind: .engineMissing, title: "The backup engine is missing",
                              text: "Install Nine Lives again, or choose restic in Settings.", action: .openSettings))
        }
        guard !i.disks.isEmpty else { return out }
        if i.fullDiskAccessLost {
            out.append(Notice(kind: .fullDiskAccess, title: "Nine Lives lost Full Disk Access",
                              text: "Backups skip Mail, Photos, Safari and other private data. If it still shows as on, turn it off and on again.",
                              action: .openFullDiskAccess))
        }
        if !i.backingUp { recency(i).map { out.append($0) } }
        for d in i.disks {
            if let v = d.lastVerification, !v.passed {
                out.append(Notice(kind: .checkFailed, title: "The check of \(d.name) found a problem",
                                  text: "Back up to another disk before you change anything on this one.",
                                  action: .showDisk(d.id), diskID: d.id))
            }
            if i.full.contains(d.id) {
                out.append(Notice(kind: .diskFull, title: "\(d.name) is full, so new backups stop",
                                  action: .freeSpace(d.id), diskID: d.id))
            } else if let n = lastResult(d, i) {
                out.append(n)
            }
        }
        return out.enumerated().sorted {
            ($0.element.kind.rawValue, $0.offset) < ($1.element.kind.rawValue, $1.offset)
        }.map(\.element)
    }

    private static func recency(_ i: Input) -> Notice? {
        let title: String
        switch Policy.staleness(disks: i.disks, now: i.now, remindAfterDays: i.remindAfterDays) {
        case .fresh: return nil
        case .neverBackedUp: title = "Your Mac has no backup yet"
        case .stale(let days): title = days == 1 ? "The last backup was 1 day ago" : "The last backup was \(days) days ago"
        }
        if let d = i.disks.first(where: { i.connected.contains($0.id) }) {
            return Notice(kind: .noRecentBackup, title: title, action: .backUp(d.id))
        }
        return Notice(kind: .noRecentBackup, title: title,
                      text: i.disks.contains { !$0.isRemote } ? "Connect a backup disk to back up." : "This Mac is offline.")
    }

    /// At most one notice about how the last backup or check of this disk ended.
    private static func lastResult(_ d: KnownDisk, _ i: Input) -> Notice? {
        // A disk that was forgotten and added again starts fresh.
        let results = i.history.filter {
            $0.diskID == d.id && $0.end >= d.addedAt && $0.outcome != .cancelled && $0.outcome != .skipped
        }
        let reachable = d.isRemote || i.connected.contains(d.id)

        // A dropped connection says nothing about whether an earlier problem was solved.
        let decisive = results.first { !($0.outcome == .failed && $0.knownProblem == .connectionLost) }
        let problems = [decisive?.outcome == .failed ? decisive?.knownProblem : nil,
                        d.checkFailure?.problem.flatMap { BackupProblem(rawValue: $0) }]
        if let p = problems.compactMap({ $0 }).first(where: { $0.needsUser && (reachable || $0.isAboutMac) }) {
            return Notice(kind: p == .hostKeyChanged ? .hostKeyChanged : .needsFix, title: title(p, d.name),
                          action: .showDisk(d.id), diskID: d.id)
        }
        if reachable, results.prefix(while: { $0.outcome == .failed }).count >= failuresBeforeNotice {
            return Notice(kind: .keepsFailing, title: "Backups to \(d.name) keep failing", action: .showDisk(d.id), diskID: d.id)
        }
        if i.interrupted.contains(d.id) {
            return Notice(kind: .interrupted, title: "Backups to \(d.name) keep getting interrupted",
                          action: .showDisk(d.id), diskID: d.id)
        }
        if let last = results.first, last.outcome == .failed, !(i.scheduled && reachable),
           !i.disks.contains(where: { ($0.lastBackup ?? .distantPast) > last.end }) {
            return Notice(kind: .lastBackupFailed, title: "The last backup to \(d.name) failed", action: .showDisk(d.id), diskID: d.id)
        }
        return nil
    }

    private static func title(_ p: BackupProblem, _ name: String) -> String {
        switch p {
        case .hostKeyChanged: "The identity of \(name) changed, so backups to it are paused"
        case .keyRejected: "\(name) does not accept the Nine Lives key"
        case .sftpMissing: "\(name) does not offer SFTP, which Nine Lives needs"
        case .passphrase: "Nine Lives needs the passphrase of \(name)"
        case .repositoryMissing: "The backup folder on \(name) is missing"
        case .repositoryChanged: "The backup folder on \(name) was replaced or changed"
        case .diskReadOnly: "\(name) is read-only"
        case .noSources: "The folders to back up do not exist"
        case .macFull: "This Mac is almost out of disk space"
        case .locationFull, .accessDenied, .connectionLost: "The last backup to \(name) failed"
        }
    }
}

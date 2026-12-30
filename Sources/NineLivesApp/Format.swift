import SwiftUI
import NineLivesCore

enum Fmt {
    static func bytes(_ n: Int64) -> String {
        n.formatted(.byteCount(style: .file, spellsOutZero: false))
    }

    static func relative(_ d: Date) -> String {
        if abs(d.timeIntervalSinceNow) < 60 { return "just now" }
        return d.formatted(.relative(presentation: .named, unitsStyle: .wide))
    }

    static func duration(_ t: TimeInterval) -> String {
        let s = Int(t)
        if s < 60 { return "\(s) sec" }
        if s < 3600 { return "\(s / 60) min" }
        return "\(s / 3600) h \((s % 3600) / 60) min"
    }

    /// Time left, rounded up and kept rough: whole minutes below 5 minutes, then 5 minutes, then 15 minutes.
    static func timeLeft(_ t: TimeInterval) -> String {
        let m = Int((t / 60).rounded(.up))
        if m <= 1 { return "About a minute left" }
        if m < 5 { return "About \(m) min left" }
        if m < 60 { return "About \((m + 4) / 5 * 5) min left" }
        let q = (m + 14) / 15 * 15
        return q % 60 == 0 ? "About \(q / 60) h left" : "About \(q / 60) h \(q % 60) min left"
    }

    /// The backup's kind and rough time left, for progress views.
    static func backupStatus(_ info: ProgressInfo, now: SuspendingClock.Instant) -> String {
        let phase = switch info.finishing {
        case .checkingFolders: "Backup saved · Checking folders"
        case .cleaningUp: "Backup saved · Removing old backups"
        case .measuring: "Backup saved · Measuring disk use"
        case nil:
            switch info.kind {
            case .quick: "Quick backup, only changed folders"
            case .full: "Full backup, every folder"
            case nil: "Deciding between a quick and a full backup"
            }
        }
        if let left = info.remaining(now: now) { return "\(phase) · \(timeLeft(left))" }
        let elapsed = duration(info.elapsed(now: now))
        guard let previous = info.expectedDuration else { return "\(phase) · \(elapsed) elapsed" }
        return "\(phase) · \(elapsed) elapsed · Last time took \(duration(previous))"
    }

    static func summary(_ stats: ArchiveStatsLike?) -> String {
        guard let stats else { return "" }
        return "\(stats.files.formatted()) files, \(bytes(stats.newBytes)) new"
    }
}

struct ArchiveStatsLike {
    var files: Int64
    var newBytes: Int64
}

extension BackupRecord {
    var statsLike: ArchiveStatsLike? {
        stats.map { ArchiveStatsLike(files: $0.fileCount, newBytes: $0.deduplicatedSize) }
    }
}

struct RelativeDateText: View {
    let date: Date
    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { _ in
            Text(Fmt.relative(date))
        }
    }
}

struct Card<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }
}

struct StatusSymbol: View {
    let status: OverallStatus
    var size: Double = 44

    var body: some View {
        switch status {
        case .needsSetup: Image(systemName: "externaldrive.badge.plus").font(.system(size: size)).foregroundStyle(.secondary)
        case .running: ProgressView().controlSize(.large)
        case .ok: Image(systemName: "checkmark.circle.fill").font(.system(size: size)).foregroundStyle(.green)
        case .attention: Image(systemName: "exclamationmark.triangle.fill").font(.system(size: size)).foregroundStyle(.orange)
        }
    }
}

func statusTitle(_ status: OverallStatus) -> String {
    switch status {
    case .needsSetup: "Set up your first backup disk"
    case .running(let t): t
    case .ok: "Your Mac is backed up"
    case .attention: "Nine Lives needs your attention"
    }
}

func revealInFinder(_ url: URL) {
    NSWorkspace.shared.activateFileViewerSelecting([url])
}


extension KnownDisk {
    func symbol(connected: Bool) -> String {
        isRemote ? (connected ? "server.rack" : "server.rack") : (connected ? "externaldrive.fill" : "externaldrive")
    }
    var offlineText: String { isRemote ? "Offline" : "Not connected" }
    var onlineText: String { isRemote ? "Online" : "Connected" }
}

/// Keep the bar and countdown in sync even when the engine is quiet.
struct BackupEstimateView: View {
    let info: ProgressInfo
    var compact = false

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { _ in
            let now = SuspendingClock.now
            VStack(alignment: .leading, spacing: compact ? 4 : 8) {
                ProgressView(value: info.fraction(now: now)).progressViewStyle(.linear)
                Text(Fmt.backupStatus(info, now: now))
                    .font(compact ? .caption : .callout)
                    .foregroundStyle(compact ? .secondary : .primary)
            }
        }
    }
}

import SwiftUI
import NineLivesCore

/// One backup disk: its state, what it is doing or how its last backup ended, and its facts on request.
struct DiskCard: View {
    @Environment(BackupCoordinator.self) private var c
    @Environment(\.openWindow) private var openWindow
    let disk: KnownDisk
    let highlighted: Bool
    let freeSpace: () -> Void
    let showPassphrase: () -> Void
    let forget: () -> Void
    @State private var showsDetails = false
    @State private var ejectError: String?

    private var connected: Bool { c.isConnected(disk) }

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                header
                VStack(alignment: .leading, spacing: 12) {
                    current
                    warnings
                    DisclosureGroup("Details", isExpanded: $showsDetails) { details.padding(.top, 6) }
                        .font(.callout)
                        .accessibilityLabel("Details of \(disk.name)")
                }
                .padding(.leading, 44)
            }
        }
        .overlay {
            RoundedRectangle(cornerRadius: 12).strokeBorder(Color.accentColor, lineWidth: 2).opacity(highlighted ? 1 : 0)
        }
        .alert("Could not eject", isPresented: Binding(get: { ejectError != nil }, set: { if !$0 { ejectError = nil } })) {
            Button("OK") {}
        } message: { Text(ejectError ?? "") }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: disk.symbol(connected: connected)).font(.title)
                .foregroundStyle(connected ? Color.accentColor : .secondary)
                .frame(width: 32)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: disk.name).font(.title3.weight(.semibold)).lineLimit(1)
                HStack(spacing: 4) {
                    connection
                    Text(verbatim: "·")
                    if let last = disk.lastBackup {
                        HStack(spacing: 3) { Text("Last backup"); RelativeDateText(date: last) }
                            .help(last.formatted(date: .long, time: .shortened))
                    } else {
                        Text("No backup yet")
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if case .backingUp(disk.id, let info) = c.activity {
                if info.lowPriority {
                    Button("Speed Up") { c.speedUpCurrent() }
                        .help("Let this backup use more of your Mac. It may slow down other apps until it ends.")
                }
                Button("Stop") { c.cancelCurrent() }
            } else if connected {
                Button("Back Up Now") { c.startBackup(diskID: disk.id, trigger: .manual) }
                    .disabled(!c.activity.isIdle || !c.engineAvailable)
            }
            actionsMenu
        }
    }

    @ViewBuilder private var connection: some View {
        if connected, c.unreachableServers.contains(disk.id) {
            Text("Not reachable").foregroundStyle(.orange)
                .help("Backups wait until the server answers.")
        } else {
            Text(!c.monitor.loaded ? "Checking…" : connected ? disk.onlineText : disk.offlineText)
        }
    }

    private var actionsMenu: some View {
        Menu("Options for \(disk.name)", systemImage: "gearshape") {
            Button("Check Backups") { c.startVerification(diskID: disk.id, byUser: true) }
                .disabled(!connected || !c.activity.isIdle)
            Button("Free Up Space…", action: freeSpace)
                .disabled(!connected || !c.activity.isIdle || disk.needsMigration)
            if connected, !disk.isRemote {
                Button("Eject") {
                    do { try c.eject(disk) } catch { ejectError = error.localizedDescription }
                }
                .disabled(!c.activity.isIdle)
            }
            if disk.mode == .repokey {
                Button("Show Recovery Passphrase…", action: showPassphrase)
            }
            Divider()
            Button("Forget Disk…", role: .destructive, action: forget)
        }
        .labelStyle(.iconOnly)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Options for \(disk.name)")
    }

    // MARK: - What happens now, or how the last backup ended

    @ViewBuilder private var current: some View {
        switch c.activity {
        case .backingUp(disk.id, let info): BackupProgressView(info: info)
        case .verifying(disk.id, let text):
            HStack { ProgressView().controlSize(.small); Text(text).font(.callout) }
        default:
            if let r = c.currentResult(of: disk) { result(r) }
        }
    }

    @ViewBuilder private func result(_ r: BackupRecord) -> some View {
        let when = r.end.formatted(date: .abbreviated, time: .shortened)
        VStack(alignment: .leading, spacing: 6) {
            if r.outcome == .failed {
                Text("Backup failed on \(when)").font(.callout.weight(.medium))
                ErrorBox(error: ShownError(r.failureText, details: r.details), muted: c.isSuperseded(r))
                if let p = r.knownProblem { ProblemHelp(problem: p, disk: disk) }
            } else {
                Text("Notes from the backup on \(when)").font(.callout.weight(.medium))
                let groups = c.noteGroups(for: r)
                ForEach(groups.prefix(5)) { g in NoteRow(group: g, record: r) }
                if groups.count > 5 {
                    HStack(spacing: 4) {
                        Text("And \(groups.count - 5) more.")
                        Button("Show in Activity") { openWindow(id: WindowID.activity) }.buttonStyle(.link)
                    }
                    .font(.callout).foregroundStyle(.secondary)
                }
                if groups.isEmpty {
                    Text("Some files changed or disappeared while the backup ran. This is normal.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder private var warnings: some View {
        if connected, c.isFull(disk) {
            HStack {
                warning("\(disk.name) is full, so new backups stop.")
                Button("Free Up Space…", action: freeSpace).disabled(!c.activity.isIdle || !c.engineAvailable)
            }
        }
        if let v = disk.lastVerification, !v.passed {
            VStack(alignment: .leading, spacing: 4) {
                Text("The check on \(v.date.formatted(date: .abbreviated, time: .omitted)) found a problem")
                    .font(.callout.weight(.medium))
                ForEach(Array(v.problems.prefix(5).enumerated()), id: \.offset) { _, p in warning(p) }
                if v.problems.count > 5 {
                    Text("And \(v.problems.count - 5) more.").font(.callout).foregroundStyle(.secondary)
                }
            }
        }
        if let f = disk.checkFailure {
            VStack(alignment: .leading, spacing: 6) {
                Text("The check on \(f.date.formatted(date: .abbreviated, time: .shortened)) did not finish")
                    .font(.callout.weight(.medium))
                ErrorBox(error: ShownError(f.message, details: f.details), muted: true)
                if let p = f.problem.flatMap(BackupProblem.init(rawValue:)), p != c.currentResult(of: disk)?.knownProblem {
                    ProblemHelp(problem: p, disk: disk)
                }
            }
        }
        if let i = c.interruptions(of: disk) {
            Text("\(i.count == 1 ? "1 attempt was" : "\(i.count) attempts were") interrupted since \(i.since.formatted(date: .abbreviated, time: .shortened)). Nine Lives keeps trying.")
                .font(.callout).foregroundStyle(.secondary)
        }
    }

    private func warning(_ text: String) -> some View {
        Label { Text(verbatim: text) } icon: { Image(systemName: "exclamationmark.triangle.fill") }
            .foregroundStyle(.orange).font(.callout)
    }

    // MARK: - Details

    private var details: some View {
        Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 6) {
            row("Last backup", disk.lastBackup.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never")
            if let t = disk.lastFullBackupDuration { row("Full backup took", Fmt.duration(t)) }
            if let t = disk.lastQuickBackupDuration { row("Quick backup took", Fmt.duration(t)) }
            if let s = disk.storedSize { row("Backups use", Fmt.bytes(s)) }
            if let v = c.connectedVolume(for: disk) { row("Free space", Fmt.bytes(v.availableCapacity)) }
            if let s = disk.remote { row("Server", "\(s.display), \(s.path)") }
            row("Protection", disk.mode == .authenticated
                ? "Disk is encrypted. Backups are tamper-proof."
                : "Backups are encrypted with a passphrase.")
            if let date = disk.coverage?.lastComparison {
                row("Folder comparison", date.formatted(date: .abbreviated, time: .shortened))
            }
            if let part = disk.verificationPart {
                row("Last data part checked", "\(part) of 100")
            }
            row("Last check", disk.lastVerification.map { v in
                (v.passed ? "Passed" : "Problem found") + ", " + v.date.formatted(date: .abbreviated, time: .omitted)
            } ?? "Not yet")
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func row(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
            Text(verbatim: value)
        }
    }
}

struct BackupProgressView: View {
    let info: ProgressInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let f = info.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                Text(Fmt.backupStatus(info)).font(.callout)
            }
            Text(info.sentBytes > 0
                 ? "\(info.files.formatted()) files · \(Fmt.bytes(info.bytes)) checked · \(Fmt.bytes(info.sentBytes)) sent"
                 : "\(info.files.formatted()) files · \(Fmt.bytes(info.bytes)) checked")
                .font(.callout).foregroundStyle(.secondary)
            // Keeps its place while empty, so the card does not change height all the time.
            Text(verbatim: info.currentPath.isEmpty ? " " : info.currentPath)
                .font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
        }
    }
}

/// How to solve a known problem.
struct ProblemHelp: View {
    @Environment(BackupCoordinator.self) private var c
    let problem: BackupProblem
    let disk: KnownDisk
    @State private var command: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let text {
                Text(verbatim: text).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if problem == .hostKeyChanged, let command {
                Text(verbatim: command).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                Button("Copy Command") { copyToPasteboard(command) }.controlSize(.small)
            }
            if problem == .keyRejected, let key = try? c.sshPublicKey() {
                Button("Copy Key") { copyToPasteboard(key) }.controlSize(.small)
            }
        }
        .task(id: disk.remote) {
            guard problem == .hostKeyChanged, let server = disk.remote else { return }
            command = await c.forgetIdentityCommand(for: server)
        }
    }

    private var text: String? {
        switch problem {
        case .hostKeyChanged:
            "If you did not reinstall the server, do not continue: someone may be intercepting the connection. If you did, run this command in Terminal and back up again. Nine Lives then trusts the new identity."
        case .keyRejected: "Add the Nine Lives key to the server again, then back up."
        case .sftpMissing: "Turn on the SFTP subsystem in the server's SSH settings, then back up."
        case .passphrase: "Forget this disk in the options menu, then add it again with your recovery passphrase. The backups stay."
        case .repositoryMissing: "Put the backup folder back if you moved it. Otherwise forget this disk and add it again to start new backups."
        case .repositoryChanged: nil
        case .diskReadOnly: "Disconnect the disk and connect it again. If that does not help, run First Aid on it in Disk Utility."
        case .noSources: "Choose what to back up in Settings."
        case .macFull: "Free up space on this Mac, then back up again."
        case .accessDenied: disk.isRemote ? nil : "This can happen when the disk is disconnected during a backup. Connect it and back up again."
        case .locationFull, .connectionLost: nil
        }
    }
}

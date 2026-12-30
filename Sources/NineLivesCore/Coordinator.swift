import Foundation
import os
import AppKit
import Network
import ResticKit

public struct ProgressInfo: Equatable, Sendable {
    public var files: Int64 = 0
    public var bytes: Int64 = 0
    /// Bytes added to the repository so far (after deduplication and compression).
    public var sentBytes: Int64 = 0
    public var currentPath = ""
    public var started = Date()
    /// The backup runs in macOS background mode, so it yields to what the user is doing.
    public var lowPriority = false
    /// Quick or full, once the engine has chosen.
    public var kind: BackupRecord.Kind?
    /// Include preparation in the estimate, just as in the saved duration.
    public var kindStarted = SuspendingClock.now
    /// How long the last backup of the same kind took to this disk, nil when unknown.
    public var expectedDuration: TimeInterval?
    /// Set once the snapshot is saved and the app cleans up or measures the backups.
    public var finishing: FinishingStep?

    mutating func begin(_ next: BackupRecord.Kind, on disk: KnownDisk, now: SuspendingClock.Instant = .now) {
        // If a quick attempt fails, start a fresh estimate for the full backup.
        if kind != nil && kind != next { kindStarted = now }
        kind = next
        // Details and the estimate use the same per-disk measurement. Older
        // measurements may include sleep until replaced by an awake duration.
        let previous = next == .quick ? disk.lastQuickBackupDuration : disk.lastFullBackupDuration
        expectedDuration = previous.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    public func elapsed(now: SuspendingClock.Instant = .now) -> TimeInterval {
        max(0, kindStarted.seconds(until: now))
    }

    public func remaining(now: SuspendingClock.Instant = .now) -> TimeInterval? {
        guard let expectedDuration else { return nil }
        let left = expectedDuration - elapsed(now: now)
        return left > 0 ? left : nil
    }

    /// The estimate covers the entire run, including cleanup. Never claim completion on a timer.
    public func fraction(now: SuspendingClock.Instant = .now) -> Double? {
        guard let expectedDuration, let left = remaining(now: now) else { return nil }
        return 1 - left / expectedDuration
    }
}

public enum Activity: Equatable, Sendable {
    case idle
    case backingUp(diskID: String, ProgressInfo)
    case verifying(diskID: String, String)
    case working(String)
    case restoring(RestoreProgress)

    public var isIdle: Bool { self == .idle }
}

public enum OverallStatus: Equatable, Sendable {
    case needsSetup
    case running(String)
    case ok
    /// There are notices.
    case attention
}

/// Owns app state and decides when to back up. All restic work runs in engine tasks.
@MainActor
@Observable
public final class BackupCoordinator {
    public private(set) var state: AppState
    public private(set) var activity: Activity = .idle
    /// How the latest restore ended, until the user dismisses it. The restore window may be closed by then.
    public private(set) var lastRestore: RestoreOutcome?
    public let monitor = DiskMonitor()
    public private(set) var engine: BackupEngine?
    /// True when the Mac has a usable network connection.
    public private(set) var networkAvailable = true
    /// True on a hotspot or in Low Data Mode, where scheduled backups to servers wait.
    public private(set) var networkMetered = false
    /// Servers that did not answer the last time a scheduled backup or check was due.
    public private(set) var unreachableServers: Set<String> = []
    /// Servers the probe reached directly. Through a proxy or jump host the probe always succeeds.
    private var directServers: Set<String> = []

    /// Large items found after a backup that wait for the user to choose.
    public private(set) var optionalFindings: [OptionalFinding] = []
    /// True when Full Disk Access was granted before but is off now. Updating the app often causes this.
    public private(set) var fullDiskAccessLost = false
    /// Called when Full Disk Access is found missing after it was granted, so the app can show its window.
    @ObservationIgnored public var onFullDiskAccessLost: (() -> Void)?

    @ObservationIgnored private var announcedFindings: Set<String> = []
    /// When a check last could not run, so an automatic one does not repeat after every backup.
    @ObservationIgnored private var checkStopped: [String: Date] = [:]
    @ObservationIgnored private let store: StateStore
    @ObservationIgnored private let secrets: SecretStore
    @ObservationIgnored private let notifier = Notifier()
    @ObservationIgnored private var currentTask: Task<Void, Never>?
    @ObservationIgnored private var backupPriority: ProcessPriority?
    @ObservationIgnored private var timer: Task<Void, Never>?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var leftoverRemoval: Task<Void, Never>?
    @ObservationIgnored private var sleeping = false
    private var wakeState: WakeState { .current(sleeping: sleeping) }
    @ObservationIgnored private var sleepActivity: NSObjectProtocol?
    @ObservationIgnored private let pathMonitor = NWPathMonitor()
    @ObservationIgnored private var probing = false
    /// Notes grouped with the folder index of the same backup. Setting one refreshes the notes.
    private var indexedNotes: [UUID: [BackupNoteGroup]] = [:]
    /// Notes grouped without an index, for the few backups shown at once.
    @ObservationIgnored private var noteCache: [UUID: [BackupNoteGroup]] = [:]
    @ObservationIgnored private var indexing: Set<UUID> = []
    public var sshKeys: SSHKeyStore { SSHKeyStore(directory: store.sshDirectory) }

    public init(store: StateStore = StateStore(), secrets: SecretStore = KeychainSecretStore()) {
        self.store = store
        self.secrets = secrets
        self.state = store.load()
        rebuildEngine()
    }

    /// Stores the folder tree of a finished backup and groups its notes with it, off the main thread.
    private func saveFolderIndex(_ folders: FolderCollector, snapshotID: String, record: BackupRecord) {
        let url = store.folderIndexURL
        let messages = record.messages, id = record.id
        Task.detached(priority: .utility) { [weak self] in
            let index = FolderIndex(folders, snapshotID: snapshotID)
            try? index.write(to: url)
            guard !messages.isEmpty else { return }
            let groups = BackupNotes.group(messages, index: index)
            await self?.setIndexedNotes(groups, for: id)
        }
    }

    private func setIndexedNotes(_ groups: [BackupNoteGroup], for id: UUID) {
        indexedNotes[id] = groups
    }

    /// The notes of a backup, grouped. Skip patterns are judged with the folder index of the same backup.
    /// The index is read in the background and not kept in memory; until it is read, notes are grouped without it.
    public func noteGroups(for r: BackupRecord) -> [BackupNoteGroup] {
        if let g = indexedNotes[r.id] { return g }
        if let g = noteCache[r.id] { return g }
        let groups = BackupNotes.group(r.messages)
        if noteCache.count >= 4 { noteCache.removeAll() }
        noteCache[r.id] = groups
        if groups.contains(where: { $0.cause != .other }), let name = r.folderIndexSnapshot ?? r.archiveName, !indexing.contains(r.id) {
            indexing.insert(r.id)
            let url = store.folderIndexURL, messages = r.messages, id = r.id
            Task.detached(priority: .utility) { [weak self] in
                // After a quick backup, the index of the full backup it was built on applies.
                guard let index = FolderIndex.load(from: url),
                      index.snapshotID.hasPrefix(name) || name.hasPrefix(index.snapshotID) else { return }
                let groups = BackupNotes.group(messages, index: index)
                await self?.setIndexedNotes(groups, for: id)
            }
        }
        return groups
    }

    // MARK: - Lifecycle

    public func start() {
        guard !started else { return }
        started = true
        let record = store.restoreRecordURL
        leftoverRemoval = Task.detached(priority: .utility) { RestoreStaging.removeLeftovers(record: record) }
        monitor.onMount = { [weak self] volume in self?.handleMount(volume) }
        monitor.start()
        pathMonitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in self?.networkChanged(path) }
        }
        pathMonitor.start(queue: DispatchQueue(label: "org.ninelives.network"))
        checkFullDiskAccess()
        NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkFullDiskAccess() }
        }
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.sleeping = true }
        }
        for event in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            nc.addObserver(forName: event, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.sleeping = false
                    self?.retryAfterWake()
                }
            }
        }
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            await self?.monitor.refresh(announce: false)
            self?.tick()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(60))
                self?.tick()
            }
        }
    }

    private func retryAfterWake() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(10), clock: .suspending)
            self?.tick()
        }
    }

    private func networkChanged(_ path: NWPath) {
        let wasOnline = networkAvailable
        networkAvailable = path.status == .satisfied
        networkMetered = path.isExpensive || path.isConstrained
        // Back up soon after the connection returns, for example when coming home.
        if networkAvailable, !wasOnline {
            Task {
                try? await Task.sleep(for: .seconds(15))
                self.tick()
            }
        }
    }

    public func requestNotificationPermission() async -> Bool { await notifier.requestAuthorization() }

    private func rebuildEngine() {
        try? FileManager.default.removeItem(at: store.legacyBorgDirectory)
        try? FileManager.default.removeItem(at: store.legacyEngineCacheDirectory)
        guard let bin = ResticBinary.locate(override: state.settings.enginePathOverride) else {
            engine = nil
            return
        }
        let nl = EngineBinary.locate(restic: bin).map {
            Engine(binary: $0, cacheDirectory: store.cacheDirectory, ssh: sshKeys.options)
        }
        engine = BackupEngine(
            restic: Restic(binary: bin, cacheDirectory: store.cacheDirectory, ssh: sshKeys.options),
            engine: nl,
            secrets: secrets,
            catalogs: CatalogStore(directory: store.catalogDirectory),
            restoreRecord: store.restoreRecordURL)
    }

    public var engineAvailable: Bool { engine != nil }

    // MARK: - State changes

    private func save() { store.save(state) }

    public func updateSettings(_ change: (inout BackupSettings) -> Void) {
        let oldPath = state.settings.enginePathOverride
        let oldRetention = state.settings.retention
        change(&state.settings)
        if state.settings.retention != oldRetention {
            // The new history setting may make room, so a full disk is tried again soon.
            for i in state.disks.indices where state.disks[i].outOfSpace == true { state.disks[i].lastFailure = nil }
        }
        if state.settings.enginePathOverride != oldPath { rebuildEngine() }
        save()
    }

    public func completeOnboarding() {
        state.onboardingComplete = true
        save()
    }

    private func updateDisk(_ id: String, _ change: (inout KnownDisk) -> Void) {
        guard let i = state.disks.firstIndex(where: { $0.id == id }) else { return }
        change(&state.disks[i])
        save()
    }

    private func addRecord(_ r: BackupRecord) {
        // Skips in a row become one record, so a long trip does not push real backups out of the history.
        if r.outcome == .skipped, let prev = state.history.first, prev.outcome == .skipped,
           prev.diskID == r.diskID, prev.postponedForSleep == r.postponedForSleep {
            var merged = r
            merged.repeats = (prev.repeats ?? 1) + 1
            merged.skippedSince = prev.skippedSince ?? prev.start
            state.history[0] = merged
            save()
            return
        }
        state.history.insert(r, at: 0)
        if state.history.count > 300 { state.history.removeLast(state.history.count - 300) }
        save()
    }

    public func disk(_ id: String) -> KnownDisk? { state.disks.first { $0.id == id } }

    public func connectedVolume(for disk: KnownDisk) -> VolumeInfo? { monitor.volume(withID: disk.id) }

    /// The connected backup disk that holds this file, for example its `HOW TO RESTORE.txt`.
    public func disk(holding file: URL) -> KnownDisk? {
        let path = file.standardizedFileURL.path
        return state.disks.first { disk in
            guard !disk.isRemote, let v = connectedVolume(for: disk) else { return false }
            let root = v.url.standardizedFileURL.path
            return path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
        }
    }

    /// A disk is connected when it is mounted. A server counts as connected when the Mac is online.
    /// The last backup found the location full, and no room was made since.
    public func isFull(_ disk: KnownDisk) -> Bool {
        guard disk.outOfSpace == true else { return false }
        return freeSpace(disk).map { $0 < BackupEngine.comfortableSpace } ?? true
    }

    /// Whether the next backup can start. Nil when unknown, as for a server.
    public func hasRoom(_ disk: KnownDisk) -> Bool? { freeSpace(disk).map { $0 > BackupEngine.minimumFreeSpace } }

    private func freeSpace(_ disk: KnownDisk) -> Int64? {
        disk.isRemote ? nil : connectedVolume(for: disk).flatMap { VolumeInspector.usableSpace(at: $0.url) }
    }

    public func isConnected(_ disk: KnownDisk) -> Bool {
        disk.isRemote ? networkAvailable : connectedVolume(for: disk) != nil
    }

    /// What the engine needs to reach this disk: its volume, nothing for a server, or an error.
    private func access(to disk: KnownDisk) throws -> VolumeInfo? {
        if disk.isRemote {
            guard networkAvailable else { throw EngineError.offline(disk.name) }
            return nil
        }
        guard let v = connectedVolume(for: disk) else { throw EngineError.diskNotConnected(disk.name) }
        return v
    }

    /// Scheduled work to a server waits on hotspots and in Low Data Mode.
    private func mayRunScheduled(_ disk: KnownDisk) -> Bool {
        !(disk.isRemote && networkMetered)
    }

    // MARK: - Disk management

    public func probeExisting(on volume: VolumeInfo) async -> ExistingRepository {
        guard let engine else { return .none }
        return await engine.probeExisting(on: volume)
    }

    public func addNewDisk(_ volume: VolumeInfo, passphrase: String?) async throws {
        guard let engine else { throw EngineError.engineMissing }
        let disk = try await engine.createDisk(on: volume, passphrase: passphrase)
        state.disks.removeAll { $0.id == disk.id }
        state.disks.append(disk)
        save()
    }

    public func adoptDisk(_ volume: VolumeInfo, passphrase: String?) async throws {
        guard let engine else { throw EngineError.engineMissing }
        let disk = try await engine.adoptDisk(on: volume, passphrase: passphrase)
        state.disks.removeAll { $0.id == disk.id }
        state.disks.append(disk)
        save()
    }

    // MARK: - Servers

    /// Creates the SSH key if needed and returns the public key to install on the server.
    public func sshPublicKey() throws -> String { try sshKeys.ensureKey() }

    public func probeServer(_ server: RemoteServer, passphrase: String = "") async -> ServerProbe {
        guard let engine else { return .failed(EngineError.engineMissing.localizedDescription, details: nil) }
        do { try sshKeys.ensureKey() } catch { return .failed(error.localizedDescription, details: nil) }
        return await engine.probeServer(server, passphrase: passphrase)
    }

    public func addServer(_ server: RemoteServer, passphrase: String, existing: Bool) async throws {
        guard let engine else { throw EngineError.engineMissing }
        try sshKeys.ensureKey()
        let disk = existing
            ? try await engine.adoptServer(server, passphrase: passphrase)
            : try await engine.createServer(server, passphrase: passphrase)
        state.disks.append(disk)
        save()
    }

    /// Stops using a disk. The backups on it stay untouched.
    public func forgetDisk(_ id: String, removePassphrase: Bool = false) {
        state.disks.removeAll { $0.id == id }
        unreachableServers.remove(id)
        if removePassphrase { secrets.removePassphrase(for: id) }
        save()
    }

    public func recoveryPassphrase(for disk: KnownDisk) -> String? {
        disk.mode == .repokey ? secrets.passphrase(for: disk.id) : nil
    }

    public func eject(_ disk: KnownDisk) throws {
        guard let v = connectedVolume(for: disk) else { return }
        try NSWorkspace.shared.unmountAndEjectDevice(at: v.url)
    }

    // MARK: - Scheduling

    private func handleMount(_ volume: VolumeInfo) {
        guard let disk = disk(volume.id) else { return }
        startBackup(diskID: disk.id, trigger: .plugIn)
    }

    /// Server backups run only when the server answers, so a laptop away from the server's network stays quiet.
    private func probeThenRun(_ disk: KnownDisk, _ action: @escaping @MainActor (BackupCoordinator) -> Void) {
        guard let remote = disk.remote, !probing else { return }
        probing = true
        Task {
            let probe = await ServerReachability.probe(remote)
            let ok = probe.reachable
            if probe.direct { directServers.insert(disk.id) } else { directServers.remove(disk.id) }
            probing = false
            if ok { unreachableServers.remove(disk.id) } else { unreachableServers.insert(disk.id) }
            if ok, activity.isIdle, networkAvailable, mayRunScheduled(disk), wakeState.ready(at: Date()) {
                action(self)
            }
        }
    }

    /// Records that access is on, or reports once when it went missing after it was granted.
    public func checkFullDiskAccess() {
        if Permissions.hasFullDiskAccess() {
            fullDiskAccessLost = false
            if !state.hadFullDiskAccess {
                state.hadFullDiskAccess = true
                save()
            }
            return
        }
        guard state.hadFullDiskAccess, !fullDiskAccessLost else { return }
        fullDiskAccessLost = true
        notifier.post(title: "Nine Lives lost Full Disk Access",
                      body: "macOS turned it off, often after an update. Turn it on again so your backups include all your files.",
                      id: "full-disk-access", sound: true)
        onFullDiskAccessLost?()
    }

    public func tick() {
        let now = Date()
        guard wakeState.ready(at: now) else { return }
        checkFullDiskAccess()
        // restic may have been installed since.
        if engine == nil { rebuildEngine() }
        remindIfStale(now: now)
        guard activity.isIdle, engine != nil else { return }
        let power = PowerState.current()
        guard Policy.canRunOnPower(onBattery: power.onBattery, percent: power.percent,
                                   pauseOnLowBattery: state.settings.pauseOnLowBattery) else { return }
        for disk in state.disks where isConnected(disk) && mayRunScheduled(disk) && state.settings.intervalMinutes > 0 {
            if Policy.isBackupDue(lastBackup: disk.lastBackup, now: now, intervalMinutes: state.settings.intervalMinutes,
                                  lastFailure: disk.lastFailure, outOfSpace: isFull(disk)) {
                if disk.isRemote {
                    probeThenRun(disk) { $0.startBackup(diskID: disk.id, trigger: .scheduled) }
                    continue
                }
                startBackup(diskID: disk.id, trigger: .scheduled)
                return
            }
        }
        for disk in state.disks where isConnected(disk) && mayRunScheduled(disk) && disk.lastFailure == nil {
            if Policy.isVerificationDue(last: disk.lastVerification, now: now, everyDays: state.settings.verifyEveryDays),
               disk.lastBackup != nil, mayCheckAgain(disk.id) {
                if disk.isRemote {
                    probeThenRun(disk) { $0.startVerification(diskID: disk.id) }
                    continue
                }
                startVerification(diskID: disk.id)
                return
            }
        }
    }

    private func mayCheckAgain(_ diskID: String) -> Bool {
        checkStopped[diskID].map { Date().timeIntervalSince($0) >= 86_400 } ?? true
    }

    private func remindIfStale(now: Date) {
        guard state.onboardingComplete else { return }
        let s = Policy.staleness(disks: state.disks, now: now, remindAfterDays: state.settings.remindAfterDays)
        guard s != .fresh, Policy.shouldReminder(now: now, lastReminder: state.lastStaleReminder) else { return }
        let suggestion = state.disks.min { ($0.lastBackup ?? .distantPast) < ($1.lastBackup ?? .distantPast) }?.name ?? "your backup disk"
        switch s {
        case .stale(let days):
            notifier.post(title: "Your Mac needs a backup",
                          body: "The last backup was \(days) days ago. Plug in \(suggestion) to back up.", id: "stale", sound: true)
        case .neverBackedUp:
            notifier.post(title: "No backup yet", body: "Plug in \(suggestion) to make your first backup.", id: "stale")
        case .fresh: break
        }
        state.lastStaleReminder = now
        save()
    }

    // MARK: - Backup

    public func startBackup(diskID: String, trigger: BackupTrigger) {
        guard activity.isIdle, let engine, let disk = disk(diskID) else { return }
        let volume: VolumeInfo?
        do { volume = try access(to: disk) } catch { return }
        // A backup someone asked for runs at normal priority. Automatic ones yield to the user.
        let priority = ProcessPriority(background: trigger != .manual)
        backupPriority = priority
        var info = ProgressInfo()
        info.started = Date()
        info.lowPriority = priority.isBackground
        activity = .backingUp(diskID: diskID, info)
        currentTask = Task {
            await ProcessPriority.$current.withValue(priority) {
                await self.performBackup(engine: engine, disk: disk, volume: volume, trigger: trigger)
            }
        }
    }

    public func cancelCurrent() { currentTask?.cancel() }

    /// Lets the running backup use the Mac at normal priority until it ends.
    public func speedUpCurrent() {
        guard case .backingUp(let id, var info) = activity, let backupPriority else { return }
        backupPriority.raise()
        info.lowPriority = false
        activity = .backingUp(diskID: id, info)
    }

    private func beginKeepAwake(_ reason: String) {
        sleepActivity = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .suddenTerminationDisabled], reason: reason)
    }

    private func endKeepAwake() {
        if let a = sleepActivity { ProcessInfo.processInfo.endActivity(a) }
        sleepActivity = nil
    }

    /// Records the kind of backup the engine chose and how long the last one of that kind took.
    private func backupStarting(_ kind: BackupRecord.Kind) {
        guard case .backingUp(let id, var info) = activity else { return }
        guard let disk = disk(id) else { return }
        info.begin(kind, on: disk)
        activity = .backingUp(diskID: id, info)
    }

    private func backupFinishing(_ step: FinishingStep) {
        guard case .backingUp(let id, var info) = activity else { return }
        info.finishing = step
        info.currentPath = ""
        activity = .backingUp(diskID: id, info)
    }

    private func updateProgress(_ p: CreateProgress) {
        // A late progress line must not bring back the last file once the snapshot is saved.
        guard case .backingUp(let id, var info) = activity, info.finishing == nil else { return }
        info.files = p.fileCount
        info.bytes = p.originalSize
        info.sentBytes = p.deduplicatedSize
        info.currentPath = p.currentPath
        activity = .backingUp(diskID: id, info)
    }

    private func performBackup(engine: BackupEngine, disk: KnownDisk, volume: VolumeInfo?, trigger: BackupTrigger) async {
        let start = Date()
        let awakeStart = SuspendingClock.now
        beginKeepAwake("Backing up to \(disk.name)")
        var record = BackupRecord(diskID: disk.id, diskName: disk.name, start: start, end: start, outcome: .success, trigger: trigger)
        record.fullDiskAccess = BackupEngine.fullDiskAccess()
        var createdFolders: FolderCollector?
        var snapshotID = ""
        var ejected = false
        var ejectProblem = false
        var checkedBeforeEject = false

        do {
            var disk = disk
            var migrationWarning: String?
            if disk.needsMigration {
                let m = try await engine.migrate(disk: disk, on: volume)
                disk = m.disk
                migrationWarning = m.warning
                updateDisk(disk.id) { $0 = disk }
                if let w = m.warning {
                    notifier.post(title: "Old backups removed", body: w, id: "migrate-\(disk.id)", sound: true)
                }
            }
            let result = try await engine.runBackup(disk: disk, on: volume, settings: state.settings, starting: { [weak self] k in
                Task { @MainActor in self?.backupStarting(k) }
            }, finishing: { [weak self] step in
                Task { @MainActor in self?.backupFinishing(step) }
            }) { [weak self] p in
                Task { @MainActor in self?.updateProgress(p) }
            }
            let end = Date()
            record.end = end
            record.archiveName = result.create.archiveName
            record.stats = result.create.stats
            record.kind = result.kind
            record.folderIndexSnapshot = result.folderIndexSnapshot
            record.messages = (migrationWarning.map { [$0] } ?? []) + result.create.warnings + result.maintenanceWarnings
            record.outcome = record.messages.isEmpty ? .success : .warning
            createdFolders = result.create.folders
            let elapsed = awakeStart.seconds()
            record.awakeDuration = elapsed
            let seconds = Int(elapsed)
            backupLog.info("\(result.kind.rawValue, privacy: .public) backup to \(disk.name, privacy: .private) took \(seconds) s")
            snapshotID = result.create.archiveID
            updateDisk(disk.id) {
                $0.repoFolder = result.disk.repoFolder
                $0.remote = result.disk.remote
                $0.legacyFolder = result.disk.legacyFolder
                $0.lastPrune = result.disk.lastPrune
                $0.coverage = result.disk.coverage
                $0.lastBackup = end
                $0.lastBackupStats = result.create.stats
                $0.lastBackupSample = result.create.sample.isEmpty
                    ? nil : BackupSample(snapshotID: result.create.archiveID, files: result.create.sample)
                $0.lastBackupDuration = elapsed
                switch result.kind {
                case .full: $0.lastFullBackupDuration = elapsed
                case .quick: $0.lastQuickBackupDuration = elapsed
                }
                $0.storedSize = result.storedSize ?? $0.storedSize
                $0.repositoryID = $0.repositoryID ?? result.repositoryID
                $0.lastFailure = nil
                $0.outOfSpace = nil
                $0.checkFailure = nil
                $0.incremental = result.incremental
                if let volume {
                    $0.capacity = volume.totalCapacity
                    $0.name = volume.name
                }
            }
            if let problem = result.disk.coverage?.problems.first {
                notifier.post(title: "Check folder coverage on " + disk.name, body: problem, id: "coverage-" + disk.id, sound: true)
            }
            unreachableServers.remove(disk.id)
            if trigger == .plugIn, state.settings.ejectAfterPlugIn, !disk.isRemote {
                if let current = self.disk(disk.id),
                   Policy.isVerificationDue(last: current.lastVerification, now: Date(), everyDays: state.settings.verifyEveryDays),
                   mayCheckAgain(current.id), !Task.isCancelled {
                    checkedBeforeEject = true
                    activity = .verifying(diskID: current.id, "Checking before ejection…")
                    await ProcessPriority.$current.withValue(nil) {
                        await performVerification(engine: engine, disk: current, volume: volume, byUser: false)
                    }
                }
                if !Task.isCancelled, state.settings.ejectAfterPlugIn, connectedVolume(for: disk) != nil {
                    do { try eject(disk); ejected = true } catch { ejectProblem = true }
                }
            }
        } catch {
            record.end = Date()
            record.awakeDuration = awakeStart.seconds()
            if Task.isCancelled || error is CancellationError {
                record.outcome = .cancelled
            } else if disk.isRemote, Self.isConnectionLost(error) {
                record.details = Self.details(error)
                record.outcome = trigger == .manual ? .failed : .skipped
                if trigger == .scheduled, wakeState.interruptedBySleep(start: start, end: record.end) {
                    record.postponedForSleep = true
                    record.messages = ["The Mac went to sleep and the connection to \(disk.name) dropped. Nine Lives will try again when the Mac is awake and connected."]
                    // Leave the backup due, even if the wake notification arrived before SSH timed out.
                    retryAfterWake()
                } else {
                    record.problem = BackupProblem.connectionLost.rawValue
                    record.messages = [trigger == .manual
                        ? "The connection to \(disk.name) dropped. Check that \(disk.name) is on and awake, then try again."
                        : "The connection to \(disk.name) dropped, so this backup did not finish. Nine Lives tries again when \(disk.name) is reachable."]
                    if trigger != .manual { updateDisk(disk.id) { $0.lastFailure = Date() } }
                }
            } else {
                record.outcome = .failed
                record.messages = [Self.friendly(error)]
                record.details = Self.details(error)
                // "No space left" can also be about the Mac's own disk.
                let full = Self.isOutOfSpace(error) && (error is EngineError || (freeSpace(disk) ?? 0) < BackupEngine.comfortableSpace)
                let problem = Self.isOutOfSpace(error) ? (full ? .locationFull : .macFull) : BackupProblem(error)
                if Self.isGone(volume) {
                    // What restic reports about a missing disk, such as a missing backup folder, is not the cause.
                    record.messages = ["\(disk.name) was disconnected during the backup."]
                } else {
                    record.problem = problem?.rawValue
                    if problem == .macFull {
                        record.messages = ["This Mac is almost out of disk space, so the backup could not finish."]
                    }
                }
                updateDisk(disk.id) {
                    if full { $0.outOfSpace = true }
                    if full || trigger == .scheduled { $0.lastFailure = Date() }
                }
            }
        }

        endKeepAwake()
        addRecord(record)
        if let folders = createdFolders { saveFolderIndex(folders, snapshotID: snapshotID, record: record) }
        activity = .idle
        backupPriority = nil
        notifyBackupFinished(record, disk: disk, ejected: ejected, ejectProblem: ejectProblem)
        currentTask = nil
        if record.outcome == .success || record.outcome == .warning { scanForOptionalItems() }
        if record.outcome == .success || record.outcome == .warning, !ejected, !checkedBeforeEject, !Task.isCancelled {
            // Verification runs right after a backup when it is due and the disk is still connected.
            if trigger == .manual || wakeState.ready(at: Date()), let d = self.disk(disk.id),
               Policy.isVerificationDue(last: d.lastVerification, now: Date(), everyDays: state.settings.verifyEveryDays),
               mayCheckAgain(d.id) {
                startVerification(diskID: d.id, byUser: trigger == .manual)
            }
        }
    }

    // MARK: - Large optional items

    private func scanForOptionalItems() {
        let settings = state.settings
        Task { [weak self] in
            let findings = await Task.detached(priority: .utility) {
                OptionalScanner.scan(rules: settings.rules, answered: settings.answeredRuleIDs,
                                     answeredPaths: Set(settings.pathChoices.keys), sources: settings.sources)
            }.value
            guard let self else { return }
            self.optionalFindings = findings
            let fresh = findings.filter { !self.announcedFindings.contains($0.id) }
            guard !fresh.isEmpty else { return }
            self.announcedFindings.formUnion(fresh.map(\.id))
            let names = fresh.prefix(2).map { "\($0.title) (\(Self.sizeText($0.size)))" }.joined(separator: ", ")
            self.notifier.post(title: "Large items are not backed up yet",
                               body: "\(names)\(fresh.count > 2 ? " and more" : ""). Open Nine Lives to choose.",
                               id: "optional-items")
        }
    }

    private static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    /// Answers for every item of this kind, now and later. Backing up stops skipping the kind.
    public func answerOptional(_ finding: OptionalFinding, backUp: Bool) {
        updateSettings {
            if let i = $0.rules.firstIndex(where: { $0.id == finding.id }) { $0.rules[i].enabled = !backUp }
            if !$0.answeredRuleIDs.contains(finding.id) { $0.answeredRuleIDs.append(finding.id) }
            for path in finding.paths { $0.pathChoices[path] = nil }
        }
        optionalFindings.removeAll { $0.id == finding.id }
    }

    /// Answers for one item. The kind stays unanswered, so new items of it are asked about later.
    public func answerOptional(_ item: OptionalItem, in finding: OptionalFinding, backUp: Bool) {
        updateSettings { $0.pathChoices[item.path] = backUp }
        guard let i = optionalFindings.firstIndex(where: { $0.id == finding.id }) else { return }
        optionalFindings[i].items.removeAll { $0.path == item.path }
        if optionalFindings[i].items.isEmpty { optionalFindings.remove(at: i) }
    }

    /// Adds a rule that skips this folder from the next backup on.
    public func skip(_ group: BackupNoteGroup) {
        guard BackupNotes.canSkip(group), !isSkipped(group), let folder = group.folder, let pattern = group.pattern else { return }
        updateSettings {
            $0.rules.append(ExcludeRule(id: UUID().uuidString, title: (folder as NSString).abbreviatingWithTildeInPath,
                                        detail: "Added by you from backup notes", kind: .absolute,
                                        value: pattern, builtIn: false))
        }
    }

    /// True when enabled rules already skip every folder of the group.
    public func isSkipped(_ group: BackupNoteGroup) -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let patterns = state.settings.rules.filter(\.enabled).compactMap { $0.pattern(home: home) }
        return !group.folders.isEmpty && group.folders.allSatisfy { f in patterns.contains { FolderGlob.covers($0, f) } }
    }

    /// Forgets a single-item answer, so the item is asked about again after the next backup.
    public func forgetChoice(path: String) {
        updateSettings { $0.pathChoices[path] = nil }
    }

    private func notifyBackupFinished(_ r: BackupRecord, disk: KnownDisk, ejected: Bool, ejectProblem: Bool) {
        switch r.outcome {
        case .success, .warning:
            guard r.trigger != .scheduled, state.settings.notifyOnSuccess else { return }
            let files = r.stats.map { "\($0.fileCount.formatted()) files checked. " } ?? ""
            let tail = ejected ? "\(disk.name) was ejected. You can unplug it."
                : ejectProblem ? "\(disk.name) could not be ejected because files on it are in use."
                : "\(disk.name) is up to date."
            let title = r.outcome == .warning ? "Backup finished with notes" : "Backup finished"
            notifier.post(title: title, body: files + tail, id: "backup-\(disk.id)", sound: true)
        case .failed:
            // A server out of reach gives a skipped run, so a failure here needs the user.
            notifier.post(title: "Backup failed", body: r.messages.first ?? "Something went wrong.", id: "backup-\(disk.id)", sound: true)
        case .cancelled, .skipped:
            break
        }
    }

    // MARK: - Verification

    /// `byUser` is true when someone chose Check Backups and is waiting for the result.
    public func startVerification(diskID: String, byUser: Bool = false) {
        guard activity.isIdle, let engine, let disk = disk(diskID) else { return }
        let volume: VolumeInfo?
        do { volume = try access(to: disk) } catch { return }
        activity = .verifying(diskID: diskID, "Starting…")
        beginKeepAwake("Checking backups on \(disk.name)")
        // Verification can start at the end of a backup; it must not inherit that backup's priority.
        currentTask = ProcessPriority.$current.withValue(nil) { Task {
            defer { endKeepAwake() }
            await performVerification(engine: engine, disk: disk, volume: volume, byUser: byUser)
            activity = .idle
            currentTask = nil
        } }
    }

    private func performVerification(engine: BackupEngine, disk: KnownDisk, volume: VolumeInfo?, byUser: Bool) async {
        let diskID = disk.id
        do {
            let summary = try await engine.verify(disk: disk, on: volume) { [weak self] text in
                Task { @MainActor in
                    if case .verifying(let id, _) = self?.activity { self?.activity = .verifying(diskID: id, text) }
                }
            }
            // A disk that disappears during a check gives errors that say nothing about its backups.
            if !summary.passed, Self.isGone(volume) { throw EngineError.diskNotConnected(disk.name) }
            checkStopped[diskID] = nil
            updateDisk(diskID) {
                $0.lastVerification = summary
                $0.checkFailure = nil
                if summary.passed { $0.verificationPart = disk.nextVerificationPart }
            }
            if !summary.passed {
                notifier.post(title: "Backup check found a problem", body: summary.problems.first ?? "Open Nine Lives for details.",
                              id: "verify-\(diskID)", sound: true)
            }
        } catch let failure {
            let error = Self.checkError(failure, volume: volume, disk: disk)
            if Task.isCancelled || error is CancellationError {
                // Stopped: the previous result stays.
            } else if disk.isRemote, Self.isConnectionLost(error) {
                // The check learned nothing about the backups, so the previous result stays and the check
                // stays due. A scheduled check waits like a skipped backup; the next good backup starts it.
                backupLog.info("Check of \(disk.name, privacy: .private) stopped: connection lost")
                let message = "The connection to \(disk.name) dropped. Check that \(disk.name) is on and awake, then try again."
                updateDisk(diskID) {
                    $0.checkFailure = CheckFailure(date: Date(), message: message, details: Self.details(error),
                                                   problem: BackupProblem.connectionLost.rawValue)
                    if !byUser { $0.lastFailure = Date() }
                }
                if byUser {
                    notifier.post(title: "The check did not finish", body: message, id: "verify-\(diskID)", sound: false)
                }
            } else if Self.preventsCheck(error, remote: disk.isRemote) {
                checkStopped[diskID] = Date()
                // A check writes its test files on this Mac, not on the backup location.
                let macFull = Self.isOutOfSpace(error)
                let message = macFull ? "This Mac is almost out of disk space, so the check could not finish." : Self.friendly(error)
                updateDisk(diskID) {
                    $0.checkFailure = CheckFailure(date: Date(), message: message, details: Self.details(error),
                                                   problem: (macFull ? .macFull : BackupProblem(error))?.rawValue)
                    if !byUser { $0.lastFailure = Date() }
                }
                notifier.post(title: "The check did not finish", body: message, id: "verify-\(diskID)", sound: byUser)
            } else {
                let summary = VerificationSummary(date: Date(), repositoryOK: false, filesRestored: 0, problems: [Self.friendly(error)])
                updateDisk(diskID) { $0.lastVerification = summary; $0.checkFailure = nil }
            }
        }
    }

    // MARK: - Free up space

    /// What can be removed from a full disk or server. Changes nothing.
    public func cleanUpPlan(for disk: KnownDisk) async throws -> CleanUpPlan {
        let v = try access(to: disk)
        let settings = state.settings
        return try await exclusive("Looking for old backups…") { try await $0.cleanUpPlan(disk: disk, on: v, settings: settings) }
    }

    /// Removes the backups in the choice. This cannot be undone.
    public func cleanUp(_ choice: CleanUpChoice, on disk: KnownDisk) async throws {
        let v = try access(to: disk)
        let stored = try await exclusive("Removing old backups…") { try await $0.cleanUp(choice, disk: disk, on: v) }
        updateDisk(disk.id) {
            $0.storedSize = stored ?? $0.storedSize
            $0.outOfSpace = nil
            $0.lastFailure = nil
        }
        await monitor.refresh(announce: false)
    }

    // MARK: - Restore support

    private func exclusive<T>(_ description: String, _ work: (BackupEngine) async throws -> T) async throws -> T {
        guard let engine else { throw EngineError.engineMissing }
        guard activity.isIdle else { throw EngineError.busy }
        activity = .working(description)
        beginKeepAwake(description)
        defer { endKeepAwake(); activity = .idle }
        return try await work(engine)
    }

    public func archives(for disk: KnownDisk) async throws -> [ArchiveInfo] {
        let v = try access(to: disk)
        return try await exclusive("Reading backups…") { try await $0.archives(disk: disk, on: v) }
    }

    /// Never offer stale results from the full scan underlying a quick backup.
    public func folderSuggestions(snapshot: String, query: String) async -> [String] {
        if let record = state.history.first(where: { $0.archiveName == String(snapshot.prefix(8)) }),
           record.kind == .quick { return [] }
        let url = store.folderIndexURL
        let task = Task.detached(priority: .utility) {
            guard let index = FolderIndex.load(from: url), index.snapshotID == snapshot else { return [String]() }
            return index.suggestions(for: query)
        }
        return await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    public func openBrowser(for disk: KnownDisk) async throws -> RestoreBrowser {
        guard let engine else { throw EngineError.engineMissing }
        return try await engine.openBrowser(disk: disk, volume: access(to: disk))
    }

    /// False without nl-engine, as in some development builds.
    public var canListVersions: Bool { engine?.engine != nil }

    /// Lists the versions of one item. Cancelling the calling task stops it.
    public func versions(of entry: CatalogEntry, in archives: [ArchiveInfo], disk: KnownDisk) async throws -> VersionList {
        let v = try access(to: disk)
        return try await exclusive("Looking for versions…") { try await $0.versions(of: entry, in: archives, disk: disk, on: v) }
    }

    public func dismissLastRestore() { lastRestore = nil }

    /// Restores the entries and puts the outcome in `lastRestore`. `cancelCurrent` stops it until the items
    /// start to move into place.
    public func restore(entries: [CatalogEntry], from archive: ArchiveInfo, disk: KnownDisk, target: RestoreTarget) async {
        // Another restore that runs will report its own outcome. Any other activity gives a busy error below.
        if case .restoring = activity { return }
        lastRestore = nil
        do {
            lastRestore = .finished(try await runRestore(entries: entries, from: archive, disk: disk, target: target))
        } catch is CancellationError {
            lastRestore = .failed("Stopped. Nothing was changed.")
        } catch {
            lastRestore = .failed(error.localizedDescription)
        }
    }

    private func runRestore(entries: [CatalogEntry], from archive: ArchiveInfo, disk: KnownDisk, target: RestoreTarget) async throws -> RestoreResult {
        let v = try access(to: disk)
        guard let engine else { throw EngineError.engineMissing }
        guard activity.isIdle else { throw EngineError.busy }
        activity = .restoring(RestoreProgress())
        beginKeepAwake("Restoring")
        let work = Task.detached(priority: .userInitiated) { [leftoverRemoval] in
            // Both use the record of temporary folders.
            await leftoverRemoval?.value
            return try await engine.restore(entries: entries, from: archive, disk: disk, on: v, target: target) { [weak self] p in
                Task { @MainActor in
                    // A late progress line must not bring back an activity that ended or an earlier step.
                    guard case .restoring(let now) = self?.activity, !now.placing || p.placing else { return }
                    self?.activity = .restoring(p)
                }
            }
        }
        currentTask = Task { await withTaskCancellationHandler { _ = await work.result } onCancel: { work.cancel() } }
        defer {
            endKeepAwake()
            activity = .idle
            currentTask = nil
        }
        return try await work.value
    }

    // MARK: - Status

    public var latestSuccess: Date? { state.disks.compactMap(\.lastBackup).max() }

    /// The results the overview shows now: the latest backup of each disk, as long as it still applies.
    public var currentResults: [BackupRecord] {
        var running: String?
        if case .backingUp(let id, _) = activity { running = id }
        // A disk that was forgotten and added again starts fresh.
        let added = Dictionary(state.disks.map { ($0.id, $0.addedAt) }, uniquingKeysWith: { a, _ in a })
        let history = state.history.filter { $0.end >= added[$0.diskID] ?? .distantFuture }
        return Self.currentResults(history: history, disks: state.disks.map(\.id), running: running)
    }

    /// The latest finished backup of each known disk that left messages, newest first. A cancelled or
    /// skipped backup says nothing new, so the one before it counts. The disk being backed up is left out:
    /// the run in progress replaces its last result.
    nonisolated public static func currentResults(history: [BackupRecord], disks: [String], running: String?) -> [BackupRecord] {
        var seen: Set<String> = []
        var out: [BackupRecord] = []
        for r in history where r.outcome != .cancelled && r.outcome != .skipped && disks.contains(r.diskID) {
            guard seen.insert(r.diskID).inserted else { continue }
            if r.diskID != running && !r.messages.isEmpty { out.append(r) }
        }
        return out
    }

    /// What the user has to do now, most serious first.
    public var notices: [Notice] {
        var backingUp = false
        if case .backingUp = activity { backingUp = true }
        return Notice.list(.init(
            now: Date(), disks: state.disks, history: state.history,
            connected: Set(state.disks.filter(isConnected).map(\.id)),
            full: Set(state.disks.filter { isConnected($0) && isFull($0) }.map(\.id)),
            interrupted: keepsSkipping, engineMissing: !engineAvailable, fullDiskAccessLost: fullDiskAccessLost,
            backingUp: backingUp, scheduled: state.settings.intervalMinutes > 0,
            remindAfterDays: state.settings.remindAfterDays))
    }

    /// Whether any disk has a recent backup.
    public var staleness: Policy.Staleness {
        Policy.staleness(disks: state.disks, now: Date(), remindAfterDays: state.settings.remindAfterDays)
    }

    /// The disks in the order the app shows them.
    public var disksByActivity: [KnownDisk] {
        Policy.byRecentActivity(state.disks, history: state.history, busy: busyDiskID)
    }

    /// The disk that is being backed up or checked.
    public var busyDiskID: String? {
        switch activity {
        case .backingUp(let id, _), .verifying(let id, _): id
        case .idle, .working, .restoring: nil
        }
    }

    /// The last result of a disk, when it left messages and still applies.
    public func currentResult(of disk: KnownDisk) -> BackupRecord? { currentResults.first { $0.diskID == disk.id } }

    /// True when another disk was backed up after this failure and there is nothing left to do about it.
    public func isSuperseded(_ r: BackupRecord) -> Bool {
        !notices.contains { $0.diskID == r.diskID } && state.disks.contains { $0.id != r.diskID && ($0.lastBackup ?? .distantPast) > r.end }
    }

    /// The command that makes the app forget the identity of a server that was reinstalled.
    public func forgetIdentityCommand(for server: RemoteServer) async -> String {
        Self.forgetIdentityCommand(target: await ServerReachability.resolve(server), knownHosts: sshKeys.knownHosts.path)
    }

    /// ssh stores an identity under the alias, or else the real host name and port, from the user's ssh config.
    nonisolated static func forgetIdentityCommand(target: ServerReachability.Target, knownHosts: String) -> String {
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let host = target.hostKeyAlias ?? (target.port == 22 ? target.host : "[\(target.host)]:\(target.port)")
        return "ssh-keygen -R \(q(host)) -f \(q(knownHosts))"
    }

    public var status: OverallStatus {
        if state.disks.isEmpty { return .needsSetup }
        switch activity {
        case .backingUp: return .running("Backing up…")
        case .verifying: return .running("Checking backups…")
        case .working(let t): return .running(t)
        case .restoring: return .running("Restoring…")
        case .idle: return notices.isEmpty && staleness == .fresh ? .ok : .attention
        }
    }

    /// Runs skipped in a row before there is a notice.
    static let skipsBeforeWarning = 3

    /// The servers whose last few runs were all skipped although they answered the probe.
    var keepsSkipping: Set<String> {
        Set(state.disks.filter { d in
            // Through a proxy the probe cannot tell whether the server is near, so skips are expected while away.
            // Until the first probe after launch the kind of connection is unknown, and there is no warning.
            d.isRemote && directServers.contains(d.id)
                && Self.skippedInARow(state.history, diskID: d.id) >= Self.skipsBeforeWarning
        }.map(\.id))
    }

    /// The attempts since the last finished backup of a disk that lost their connection.
    public struct Interruptions: Equatable, Sendable {
        public var count: Int
        public var since: Date
    }

    public func interruptions(of disk: KnownDisk) -> Interruptions? { Self.interruptions(state.history, diskID: disk.id) }

    nonisolated static func interruptions(_ history: [BackupRecord], diskID: String) -> Interruptions? {
        guard let first = history.lazy.filter({ $0.diskID == diskID && !$0.postponedForSleep }).prefix(while: { $0.outcome == .skipped }).reversed().first
        else { return nil }
        return Interruptions(count: skippedInARow(history, diskID: diskID), since: first.skippedSince ?? first.start)
    }

    nonisolated static func skippedInARow(_ history: [BackupRecord], diskID: String) -> Int {
        history.lazy.filter { $0.diskID == diskID && !$0.postponedForSleep }.prefix { $0.outcome == .skipped }.reduce(0) { $0 + ($1.repeats ?? 1) }
    }

    /// A network failure or dropped connection, as opposed to a problem the user has to fix.
    nonisolated static func isConnectionLost(_ error: Error) -> Bool {
        if case EngineError.serverUnreachable = error { return true }
        return (error as? ResticError)?.isConnectionLost == true
    }

    /// The check could not run, so it says nothing about the backups. Unknown errors are not in this group.
    nonisolated static func preventsCheck(_ error: Error, remote: Bool) -> Bool {
        if error is EngineError || isOutOfSpace(error) { return true }
        // On a local disk, words like "unexpected EOF" point at damage, not at a dropped connection.
        if let p = BackupProblem(error), remote || p != .connectionLost { return true }
        return (error as? ResticError)?.isLockProblem == true
    }

    /// True when a local disk was mounted at the start and is not any more.
    nonisolated static func isGone(_ volume: VolumeInfo?) -> Bool {
        volume.map { !FileManager.default.fileExists(atPath: $0.url.path) } ?? false
    }

    /// Errors after a disk is unplugged say nothing about its backups, for example that the folder is missing.
    nonisolated static func checkError(_ error: Error, volume: VolumeInfo?, disk: KnownDisk) -> Error {
        !(error is CancellationError) && isGone(volume) ? EngineError.diskNotConnected(disk.name) : error
    }

    nonisolated static func isOutOfSpace(_ error: Error) -> Bool {
        switch error {
        case EngineError.diskFull, EngineError.noRoomToCleanUp, EngineError.spaceNotFreed: true
        default: (error as? ResticError)?.isOutOfSpace == true
        }
    }

    static func friendly(_ error: Error) -> String {
        error.localizedDescription
    }

    /// Technical output behind an error, if there is any.
    nonisolated public static func details(_ error: Error) -> String? {
        if case EngineError.serverUnreachable(_, let details) = error { return details }
        return (error as? ResticError)?.details
    }
}

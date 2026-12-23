import Foundation
import Testing
import ResticKit
@testable import NineLivesCore

@Suite struct NoticesTests {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func ago(_ hours: Double) -> Date { now.addingTimeInterval(-hours * 3600) }

    func disk(_ id: String, server: Bool = false, last: Double? = nil, added: Double = 10_000) -> KnownDisk {
        var d = KnownDisk(id: id, name: id, mode: .repokey, diskEncrypted: false, repoFolder: "r", addedAt: ago(added))
        if server { d.remote = RemoteServer(host: "h", user: "u", path: "p") }
        d.lastBackup = last.map(ago)
        return d
    }

    func run(_ id: String, _ outcome: BackupRecord.Outcome, _ hours: Double, _ problem: BackupProblem? = nil, details: String? = nil) -> BackupRecord {
        var r = BackupRecord(diskID: id, diskName: id, start: ago(hours), end: ago(hours), outcome: outcome, messages: ["m"], trigger: .scheduled)
        r.problem = problem?.rawValue
        r.details = details
        return r
    }

    func kinds(_ disks: [KnownDisk], _ history: [BackupRecord] = [], connected: Set<String> = [],
               _ change: (inout Notice.Input) -> Void = { _ in }) -> [Notice.Kind] {
        var i = Notice.Input(now: now, disks: disks, history: history, connected: connected)
        change(&i)
        return Notice.list(i).map(\.kind)
    }

    @Test func aSingleFailureStaysInTheCard() {
        let disks = [disk("pi", server: true, last: 1), disk("usb", last: 200)]
        // Unplugged, and pi has a newer backup.
        #expect(kinds(disks, [run("usb", .failed, 100)]) == [])
        // Still connected, so it is tried again.
        #expect(kinds([disk("usb", last: 30)], [run("usb", .failed, 1)], connected: ["usb"]) == [])
    }

    @Test func aFailureThatNothingRetriesIsANotice() {
        let d = [disk("usb", last: 30)], h = [run("usb", .failed, 1)]
        #expect(kinds(d, h) == [.lastBackupFailed])
        #expect(kinds(d, h, connected: ["usb"]) { $0.scheduled = false } == [.lastBackupFailed])
    }

    @Test func threeFailuresInARow() {
        let h = [run("usb", .failed, 1), run("usb", .cancelled, 2), run("usb", .failed, 3), run("usb", .failed, 4), run("usb", .success, 5)]
        #expect(kinds([disk("usb", last: 5)], h, connected: ["usb"]) == [.keepsFailing])
        #expect(kinds([disk("usb", last: 5)], Array(h.dropFirst()), connected: ["usb"]) == [])
    }

    @Test func aKnownCauseIsANoticeUntilAGoodBackup() {
        let d = [disk("pi", server: true, last: 9)]
        let failed = run("pi", .failed, 5, .hostKeyChanged)
        #expect(kinds(d, [failed]) == [.hostKeyChanged])
        // Also while a new backup runs, and after runs that say nothing about it.
        #expect(kinds(d, [failed]) { $0.backingUp = true } == [.hostKeyChanged])
        #expect(kinds(d, [run("pi", .cancelled, 1), run("pi", .skipped, 2), run("pi", .failed, 3, .connectionLost), failed]) == [.hostKeyChanged])
        #expect(kinds(d, [run("pi", .success, 1), failed]) == [])
    }

    @Test func causesOfAnUnpluggedDiskWaitButThoseOfTheMacDoNot() {
        let d = [disk("pi", server: true, last: 1), disk("usb", last: 90)]
        #expect(kinds(d, [run("usb", .failed, 5, .diskReadOnly)]) == [])
        #expect(kinds(d, [run("usb", .failed, 5, .diskReadOnly)], connected: ["usb"]) == [.needsFix])
        #expect(kinds(d, [run("usb", .failed, 5, .macFull)]) == [.needsFix])
    }

    @Test func aDiskAddedAgainStartsFresh() {
        #expect(kinds([disk("pi", server: true, last: 1, added: 2)], [run("pi", .failed, 5, .repositoryChanged)]) == [])
    }

    @Test func checks() {
        var d = disk("usb", last: 1)
        d.lastVerification = VerificationSummary(date: ago(1), repositoryOK: false, filesRestored: 0, problems: ["x"])
        #expect(kinds([d]) == [.checkFailed])
        d.lastVerification = nil
        d.checkFailure = CheckFailure(date: ago(1), message: "m", problem: "passphrase")
        #expect(kinds([d], connected: ["usb"]) == [.needsFix])
        d.checkFailure?.problem = "from a newer version"
        #expect(kinds([d], connected: ["usb"]) == [])
    }

    @Test func recency() {
        #expect(kinds([]) == [])
        #expect(kinds([disk("usb")]) == [.noRecentBackup])
        #expect(kinds([disk("usb", last: 24 * 9)]) == [.noRecentBackup])
        #expect(kinds([disk("usb", last: 24 * 9), disk("pi", server: true, last: 1)]) == [])
        #expect(kinds([disk("usb")]) { $0.backingUp = true } == [])
        let n = Notice.list(.init(now: now, disks: [disk("a"), disk("b")], history: [], connected: ["b"]))
        #expect(n.map(\.action) == [.backUp("b")])
    }

    @Test func mostSeriousFirst() {
        var bad = disk("usb", last: 1)
        bad.lastVerification = VerificationSummary(date: ago(1), repositoryOK: false, filesRestored: 0, problems: [])
        let k = kinds([disk("pi", server: true, last: 1), bad], [run("pi", .failed, 1, .hostKeyChanged)]) {
            $0.fullDiskAccessLost = true
            $0.engineMissing = true
            $0.full = ["usb"]
        }
        #expect(k == [.engineMissing, .hostKeyChanged, .checkFailed, .diskFull, .fullDiskAccess])
    }

    @Test func causesFromErrors() {
        func p(_ text: String, code: Int32 = 1) -> BackupProblem? { BackupProblem(ResticError(exitCode: code, messages: [text])) }
        #expect(p("Host key verification failed.") == .hostKeyChanged)
        #expect(p("u@h: Permission denied (publickey).") == .keyRejected)
        #expect(p("Broken pipe") == .connectionLost)
        #expect(p("Failed to create directories: Permission denied (os error 13)") == .accessDenied)
        #expect(p("x", code: 12) == .passphrase)
        #expect(p("something else") == nil)
        #expect(BackupProblem(EngineError.repositoryChanged("d")) == .repositoryChanged)
    }

    @Test func olderFailuresAreReadAgain() {
        let long = "Error: Failed to create directories `/Volumes/Demo/Nine Lives Backups/Mac/data/69`. (kind: related to input/output operations): caused by: Permission denied (os error 13)"
        var r = run("usb", .failed, 1, details: long)
        r.messages = ["restic reported an error (code 1)."]
        #expect(r.failureText == "Nine Lives was denied access while it saved the backup.")
        #expect(r.knownProblem == .accessDenied)

        r.messages = ["Could not reach the server."]
        r.details = "Host key verification failed."
        #expect(r.failureText == "The identity of the server changed.")
        #expect(r.knownProblem == .hostKeyChanged)

        r.messages = ["usb is read-only."]
        r.details = nil
        #expect(r.failureText == "usb is read-only.")
    }

    @Test func causeIsStoredAndUnknownCausesStayReadable() throws {
        var r = run("usb", .failed, 1, .diskReadOnly)
        let enc = JSONEncoder(), dec = JSONDecoder()
        #expect(try dec.decode(BackupRecord.self, from: enc.encode(r)).knownProblem == .diskReadOnly)
        r.problem = "invented later"
        let back = try dec.decode(BackupRecord.self, from: enc.encode(r))
        #expect(back.problem == "invented later" && back.knownProblem == nil)
        // A disk stored before `checkFailure` existed.
        let old = try enc.encode(disk("usb"))
        #expect(!String(decoding: old, as: UTF8.self).contains("checkFailure"))
        #expect(try dec.decode(KnownDisk.self, from: old).checkFailure == nil)
    }

    @Test func onlyKnownCausesPreventACheck() {
        #expect(BackupCoordinator.preventsCheck(EngineError.diskNotConnected("d"), remote: false))
        #expect(BackupCoordinator.preventsCheck(ResticError(exitCode: 12), remote: false))
        #expect(!BackupCoordinator.preventsCheck(ResticError(exitCode: 1, messages: ["ciphertext verification failed"]), remote: true))
        let eof = ResticError(exitCode: 1, messages: ["unexpected EOF"])
        #expect(BackupCoordinator.preventsCheck(eof, remote: true))
        #expect(!BackupCoordinator.preventsCheck(eof, remote: false))
    }

    @Test func anUnpluggedDiskIsNotAMissingFolder() throws {
        let dir = try tempDir(), missing = ResticError(exitCode: 10)
        func problem(_ v: VolumeInfo?) -> BackupProblem? { BackupProblem(BackupCoordinator.checkError(missing, volume: v, disk: disk("usb"))) }
        #expect(problem(fakeVolume(at: dir, encrypted: false)) == .repositoryMissing)
        #expect(problem(nil) == .repositoryMissing)
        #expect(problem(fakeVolume(at: dir.appendingPathComponent("gone"), encrypted: false)) == nil)
        #expect(missing.summary == "The backup folder is missing.")
    }

    @Test func aMissingEngineShowsWithoutDisks() {
        #expect(kinds([]) { $0.engineMissing = true } == [.engineMissing])
    }

    @MainActor @Test func aDiskAddedAgainHidesItsOldFailure() throws {
        let store = StateStore(directory: try tempDir())
        var s = AppState()
        s.disks = [disk("old", added: 2), disk("same", added: 9)]
        s.history = [run("old", .failed, 5), run("same", .failed, 5)]
        store.save(s)
        #expect(BackupCoordinator(store: store).currentResults.map(\.diskID) == ["same"])
    }

    @Test func order() {
        let disks = [disk("a", last: 50), disk("b", server: true, last: 1), disk("c", last: 20), disk("new", added: 10)]
        let h = [run("a", .failed, 5)]
        #expect(Policy.byRecentActivity(disks, history: h, busy: nil).map(\.id) == ["b", "a", "new", "c"])
        #expect(Policy.byRecentActivity(disks, history: h, busy: "c").map(\.id) == ["c", "b", "a", "new"])
    }

    @Test func identityCommandUsesTheNameSSHStores() {
        func command(_ config: String, host: String = "nas", port: Int = 22) -> String {
            let t = ServerReachability.parse(sshConfig: config, fallback: .init(host: host, port: port, viaProxy: false))
            return BackupCoordinator.forgetIdentityCommand(target: t, knownHosts: "/a b/known_hosts")
        }
        #expect(command("") == "ssh-keygen -R 'nas' -f '/a b/known_hosts'")
        #expect(command("hostname 192.0.2.7\nport 2222").hasPrefix("ssh-keygen -R '[192.0.2.7]:2222' "))
        #expect(command("hostname 192.0.2.7\nport 2222\nhostkeyalias home").hasPrefix("ssh-keygen -R 'home' "))
        #expect(command("", host: "a'; rm -rf ~", port: 2222).hasPrefix("ssh-keygen -R '[a'\\''; rm -rf ~]:2222' "))
    }
}

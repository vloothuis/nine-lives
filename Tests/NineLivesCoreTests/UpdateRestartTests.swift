import Testing
@testable import NineLivesCore

@MainActor @Suite struct UpdateRestartTests {
    @Test func waitsThroughBackupAndCheck() {
        let restart = UpdateRestart()
        let backup = Activity.backingUp(diskID: "test", ProgressInfo())
        let check = Activity.verifying(diskID: "test", "Checking")
        var installs = 0
        #expect(restart.message(during: backup) == nil)
        let postponed = restart.postponeIfBusy(backup) {
            #expect(!restart.isPending)
            installs += 1
        }
        #expect(postponed)
        #expect(restart.message(during: backup)?.contains("your backup") == true)
        restart.resumeIfIdle(check)
        #expect(installs == 0)
        #expect(restart.message(during: check)?.contains("backup check") == true)
        #expect(restart.message(during: .restoring(RestoreProgress()))?.contains("restore") == true)
        #expect(restart.message(during: .working("Task"))?.contains("current task") == true)
        restart.resumeIfIdle(.idle)
        restart.resumeIfIdle(.idle)
        #expect(installs == 1)
        #expect(restart.message(during: backup) == nil)
    }

    @Test func idleInstallBelongsToSparkle() {
        let restart = UpdateRestart()
        #expect(!restart.postponeIfBusy(.idle) { Issue.record("Unexpected callback") })
        #expect(!restart.isPending)
        restart.resumeIfIdle(.idle)
    }
}

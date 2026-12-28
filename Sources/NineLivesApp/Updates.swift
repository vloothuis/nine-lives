import AppKit
import Sparkle
import NineLivesCore

/// A single Sparkle session shared by the app menu, menu bar and Settings.
@MainActor @Observable
final class Updates: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    static let shared = Updates()
    private var controller: SPUStandardUpdaterController?
    private weak var coordinator: BackupCoordinator?
    private var pendingRestart: (() -> Void)?
    private var observation: NSKeyValueObservation?
    private(set) var canCheck = false
    private(set) var availableVersion: String?
    var enabled: Bool { controller != nil }
    var checkTitle: String {
        if let availableVersion { return "Update to \(availableVersion)…" }
        return "Check for Updates…"
    }
    var automatic = false {
        didSet { controller?.updater.automaticallyChecksForUpdates = automatic }
    }

    func start(_ coordinator: BackupCoordinator) {
        // Unbundled SwiftPM runs have no feed or app to replace.
        guard controller == nil, Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil else { return }
        self.coordinator = coordinator
        let driver = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: self)
        automatic = driver.updater.automaticallyChecksForUpdates
        controller = driver
        observation = driver.updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { [weak self] updater, _ in
            Task { @MainActor in self?.canCheck = updater.canCheckForUpdates }
        }
        driver.startUpdater()
    }

    func check() {
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }

    // Surface scheduled updates in the menu even when the Dock icon is hidden.
    var supportsGentleScheduledUpdateReminders: Bool { true }
    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState) {
        availableVersion = update.displayVersionString
    }
    func standardUserDriverWillFinishUpdateSession() { availableVersion = nil }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard coordinator?.activity.isIdle == false else { return false }
        pendingRestart = installHandler
        return true
    }

    func resumeIfIdle() {
        guard coordinator?.activity.isIdle == true, let install = pendingRestart else { return }
        pendingRestart = nil
        install()
    }
}

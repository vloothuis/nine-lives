import SwiftUI
import Sparkle
import NineLivesCore

/// A single Sparkle session shared by the app menu, menu bar and Settings.
@MainActor @Observable
final class Updates: NSObject, SPUUpdaterDelegate, @preconcurrency SPUStandardUserDriverDelegate {
    static let shared = Updates()
    private var controller: SPUStandardUpdaterController?
    private weak var coordinator: BackupCoordinator?
    let restart = UpdateRestart()
    private var observation: NSKeyValueObservation?
    private(set) var canCheck = false
    private(set) var availableVersion: String?
    var enabled: Bool { controller != nil }
    var checkTitle: String {
        if restart.isPending { return "Update Ready" }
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
        guard !restart.isPending else { return }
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
        guard let coordinator else { return false }
        return restart.postponeIfBusy(coordinator.activity, install: installHandler)
    }
}

struct UpdateRestartNotice: View {
    @Environment(BackupCoordinator.self) private var coordinator

    var body: some View {
        if let message = Updates.shared.restart.message(during: coordinator.activity) {
            Label {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Update ready").font(.headline)
                    Text(message).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            } icon: {
                Image(systemName: "arrow.triangle.2.circlepath.circle.fill")
                    .font(.title2).foregroundStyle(Color.accentColor)
            }
            .accessibilityElement(children: .combine)
        }
    }
}

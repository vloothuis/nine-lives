import SwiftUI
import AppKit
import NineLivesCore

/// Ids of the app's windows.
enum WindowID {
    static let main = "main"
    static let restore = "restore"
    static let activity = "activity"
}

@MainActor @Observable
final class Navigation {
    /// Disk to show in Restore, set when a backup disk's readme is opened.
    var restoreDiskID: String?
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var openMainWindow: (() -> Void)? { didSet { flushOpenedFiles() } }
    var openFile: ((URL) -> Void)? { didSet { flushOpenedFiles() } }
    var launchedAtLogin = false
    /// Files opened before the app finished setting up.
    private var pendingFiles: [URL] = []

    /// Finder sends the backup disk's `HOW TO RESTORE.txt` here when it is double-clicked.
    func application(_ application: NSApplication, open urls: [URL]) {
        pendingFiles += urls
        flushOpenedFiles()
    }

    private func flushOpenedFiles() {
        guard let openFile, openMainWindow != nil, let last = pendingFiles.last else { return }
        pendingFiles = []
        openFile(last)
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // LSUIElement starts us as an accessory. A window may already be open
        // by didFinishLaunching, so never reset the policy there.
        let center = NotificationCenter.default
        for event in [NSWindow.didBecomeMainNotification, NSWindow.didBecomeKeyNotification] {
            center.addObserver(self, selector: #selector(windowFocused(_:)), name: event, object: nil)
        }
        center.addObserver(self, selector: #selector(windowClosing(_:)), name: NSWindow.willCloseNotification, object: nil)
    }

    private func isAppWindow(_ window: NSWindow) -> Bool {
        window.styleMask.contains(.titled) && !(window is NSPanel) && window.level == .normal
    }

    @objc private func windowFocused(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, isAppWindow(window) else { return }
        Self.showInDock()
    }

    private static func showInDock() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
    }

    /// Promote before opening, then activate after SwiftUI has presented the window.
    /// A plain activate() from an accessory can leave the previous app owning the menu bar.
    static func presentWindow(_ open: () -> Void) {
        showInDock()
        open()
        DispatchQueue.main.async {
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc private func windowClosing(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, isAppWindow(window) else { return }
        // Check after AppKit orders the closing window out. A minimized window
        // still needs its Dock icon, as does a window on another Space.
        DispatchQueue.main.async {
            if !NSApp.windows.contains(where: { self.isAppWindow($0) && ($0.isVisible || $0.isMiniaturized) }) {
                NSApp.setActivationPolicy(.accessory)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let event = NSAppleEventManager.shared().currentAppleEvent
        launchedAtLogin = event?.paramDescriptor(forKeyword: AEKeyword(keyAEPropData))?.enumCodeValue == OSType(keyAELaunchedAsLogInItem)
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { openMainWindow?() }
        return true
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

@main
struct NineLivesApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var coordinator = BackupCoordinator()
    @State private var navigation = Navigation()

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environment(coordinator)
                .environment(navigation)
        } label: {
            MenuBarLabel(delegate: delegate)
                .environment(coordinator)
                .environment(navigation)
        }
        .menuBarExtraStyle(.window)

        Window("Nine Lives", id: WindowID.main) {
            MainWindow()
                .environment(coordinator)
                .environment(navigation)
                .frame(minWidth: 620, minHeight: 480)
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 760, height: 640)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Nine Lives") { AboutPanel.show() }
                if Updates.shared.enabled {
                    Button(Updates.shared.checkTitle) { Updates.shared.check() }
                        .disabled(!Updates.shared.canCheck || Updates.shared.restart.isPending)
                }
            }
        }

        Window("Restore Files", id: WindowID.restore) {
            RestoreView()
                .environment(coordinator)
                .environment(navigation)
                .frame(minWidth: 720, minHeight: 460)
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 900, height: 620)

        Window("Activity", id: WindowID.activity) {
            ActivityView()
                .environment(coordinator)
                .frame(minWidth: 640, minHeight: 400)
        }
        .defaultLaunchBehavior(.suppressed)
        .defaultSize(width: 820, height: 560)

        Settings {
            SettingsView()
                .environment(coordinator)
                .frame(width: 560, height: 620)
        }
    }
}

struct MenuBarLabel: View {
    @Environment(BackupCoordinator.self) private var coordinator
    @Environment(Navigation.self) private var navigation
    @Environment(\.openWindow) private var openWindow
    let delegate: AppDelegate

    var symbol: String {
        // A problem stays visible while a long backup runs.
        if !coordinator.notices.isEmpty { return "externaldrive.badge.exclamationmark" }
        return switch coordinator.status {
        case .needsSetup: "externaldrive.badge.plus"
        case .running: "arrow.triangle.2.circlepath"
        case .ok: "externaldrive.badge.checkmark"
        case .attention: "externaldrive.badge.exclamationmark"
        }
    }

    var body: some View {
        Image(systemName: symbol)
            .onChange(of: coordinator.activity.isIdle) {
                Updates.shared.restart.resumeIfIdle(coordinator.activity)
            }
            .onChange(of: Updates.shared.restart.isPending) { _, pending in
                // The updater may have been opened from the menu bar with no window visible.
                if pending { delegate.openMainWindow?() }
            }
            .task {
                delegate.openMainWindow = { AppDelegate.presentWindow { openWindow(id: WindowID.main) } }
                coordinator.onFullDiskAccessLost = {
                    openWindow(id: WindowID.main)
                    NSApp.activate()
                }
                delegate.openFile = { file in
                    if let disk = coordinator.disk(holding: file) {
                        navigation.restoreDiskID = disk.id
                        AppDelegate.presentWindow { openWindow(id: WindowID.restore) }
                    } else {
                        delegate.openMainWindow?()
                    }
                }
                coordinator.start()
                Updates.shared.start(coordinator)
                if !coordinator.state.onboardingComplete || !delegate.launchedAtLogin {
                    delegate.openMainWindow?()
                }
            }
    }
}

import SwiftUI
import ResticKit
import NineLivesCore

struct SettingsView: View {
    @Environment(BackupCoordinator.self) private var c
    @State private var launchAtLogin = LaunchAtLogin.isEnabled
    @State private var loginError: String?
    @State private var inspection: String?
    @State private var inspectionResult = ""
    @State private var skipTarget: SkipTarget?
    @State private var engineVersion = ""

    private func binding<T>(_ kp: WritableKeyPath<BackupSettings, T>) -> Binding<T> {
        Binding(get: { c.state.settings[keyPath: kp] }, set: { v in c.updateSettings { $0[keyPath: kp] = v } })
    }

    var body: some View {
        Form {
            Section("General") {
                Toggle("Open Nine Lives when I log in", isOn: Binding(get: { launchAtLogin }, set: { on in
                    do { try LaunchAtLogin.set(on); launchAtLogin = on; loginError = nil } catch { loginError = error.localizedDescription }
                }))
                if let loginError { Text(loginError).font(.caption).foregroundStyle(.red) }
                Toggle("Eject the disk after a backup that starts when I plug it in", isOn: binding(\.ejectAfterPlugIn))
                Toggle("Notify me when a backup finishes", isOn: binding(\.notifyOnSuccess))
                    .onChange(of: c.state.settings.notifyOnSuccess) { _, on in
                        if on { Task { _ = await c.requestNotificationPermission() } }
                    }
            }

            Section("Schedule") {
                Picker("Back up automatically", selection: binding(\.intervalMinutes)) {
                    Text("Every 30 minutes").tag(30)
                    Text("Every hour").tag(60)
                    Text("Every 3 hours").tag(180)
                    Text("Once a day").tag(1440)
                    Text("Never").tag(0)
                }
                Text(scheduleDescription).font(.caption).foregroundStyle(.secondary)
                Toggle("Pause on battery below 20%", isOn: binding(\.pauseOnLowBattery))
                Picker("Remind me when there is no backup for", selection: binding(\.remindAfterDays)) {
                    ForEach([3, 7, 14, 30], id: \.self) { Text("\($0) days").tag($0) }
                }
                Picker("Check that backups can be restored", selection: binding(\.verifyEveryDays)) {
                    Text("Every week").tag(7)
                    Text("Every month").tag(30)
                    Text("Every 3 months").tag(90)
                    Text("Never").tag(0)
                }
            }

            Section("History to keep") {
                Picker("Keep", selection: retentionBinding) {
                    ForEach(RetentionPreset.allCases) { Text($0.title).tag($0) }
                }
                Text(retentionDescription).font(.caption).foregroundStyle(.secondary)
            }

            Section("What to back up") {
                ForEach(c.state.settings.sources, id: \.self) { path in
                    HStack {
                        Image(systemName: "folder")
                        Text(displayPath(path))
                        Spacer()
                        Button("Remove \(displayPath(path))", systemImage: "minus.circle") {
                            c.updateSettings { $0.sources.removeAll { $0 == path } }
                        }
                        .labelStyle(.iconOnly).buttonStyle(.plain).disabled(c.state.settings.sources.count < 2)
                    }
                }
                Button("Add Folder…") { addFolder { p in c.updateSettings { if !$0.sources.contains(p) { $0.sources.append(p) } } } }
            }

            Section("Important folders") {
                Text("Nine Lives warns you if a folder is missing from a new backup. Watching a folder does not override your skip rules.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(c.state.settings.importantFolders, id: \.self) { path in
                    HStack {
                        Text(verbatim: displayPath(path))
                        Spacer()
                        Button("Stop Watching") { c.updateSettings { $0.importantFolders.removeAll { $0 == path } } }
                    }
                }
                Button("Watch a Folder…") {
                    addFolder { path in
                        inspection = path
                        if c.state.settings.sources.contains(where: { $0 == "/" || path == $0 || path.hasPrefix($0 + "/") }) {
                            c.updateSettings { if !$0.importantFolders.contains(path) { $0.importantFolders.append(path) } }
                        } else {
                            inspectionResult = "Add this folder under What to back up before watching it."
                            inspection = nil
                        }
                    }
                }
            }

            Section("Skipped automatically") {
                Button("Check a File or Folder…") { chooseItem { inspection = $0 } }
                if let path = inspection {
                    Text(verbatim: displayPath(path)).font(.callout.bold())
                }
                if !inspectionResult.isEmpty {
                    Text(verbatim: inspectionResult).font(.callout).textSelection(.enabled)
                }
                ForEach(ruleCategories, id: \.self) { category in
                    DisclosureGroup {
                        ForEach(c.state.settings.rules.filter { $0.category == category }) { rule in
                            Toggle(isOn: ruleBinding(rule.id)) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(rule.title)
                                    if !rule.detail.isEmpty { Text(rule.detail).font(.caption).foregroundStyle(.secondary) }
                                }
                            }
                        }
                    } label: {
                        Toggle(category, isOn: categoryBinding(category))
                    }
                }
                Button("Skip a File or Folder…") { chooseItem { skipTarget = SkipTarget(id: $0) } }
                Text("Folders that contain a file named .nobackup are skipped too.").font(.caption).foregroundStyle(.secondary)
            }

            if !c.state.settings.pathChoices.isEmpty {
                Section("Your choices for single items") {
                    ForEach(c.state.settings.pathChoices.keys.sorted(), id: \.self) { path in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(displayPath(path))
                                Text(c.state.settings.pathChoices[path] == true ? "Backed up" : "Skipped")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Ask Again") { c.forgetChoice(path: path) }
                        }
                    }
                }
            }

            Section("Advanced") {
                LabeledContent("Backup engine", value: c.engineAvailable ? engineVersion : "Not found")
                HStack {
                    Text(c.state.settings.enginePathOverride ?? "Using the built-in restic").foregroundStyle(.secondary).lineLimit(1)
                    Spacer()
                    Button("Choose restic…") {
                        let panel = NSOpenPanel()
                        panel.canChooseFiles = true
                        panel.canChooseDirectories = false
                        if panel.runModal() == .OK, let u = panel.url { c.updateSettings { $0.enginePathOverride = u.path } }
                    }
                    if c.state.settings.enginePathOverride != nil {
                        Button("Reset") { c.updateSettings { $0.enginePathOverride = nil } }
                    }
                }
                Button("Show Data Folder in Finder") { revealInFinder(StateStore.defaultDirectory) }
            }

            if Updates.shared.enabled {
                Section("Updates") {
                    @Bindable var updates = Updates.shared
                    Toggle("Automatically check for updates", isOn: $updates.automatic)
                    HStack {
                        Text("Nine Lives " + AboutPanel.version).foregroundStyle(.secondary)
                        Spacer()
                        if !updates.restart.isPending {
                            Button(updates.checkTitle) { updates.check() }.disabled(!updates.canCheck)
                        }
                    }
                    if updates.restart.isPending {
                        UpdateRestartNotice()
                    } else {
                        Text("Nine Lives asks before installing an update and waits for active tasks to finish before restarting.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }

            Section("About") {
                Text("Nine Lives is open source software under the BSD 3-Clause license. Backups are stored with restic, so you can always restore without this app.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Settings")
        .sheet(item: $skipTarget) { SkipItemSheet(target: $0) }
        .task(id: Inspection(path: inspection, settings: c.state.settings)) {
            guard let path = inspection else { return }
            guard let engine = c.engine?.engine else {
                inspectionResult = "The built-in backup engine is unavailable."
                return
            }
            inspectionResult = "Checking skip rules…"
            do {
                let reason = try await c.state.settings.explain(path, using: engine)
                if !Task.isCancelled {
                    inspectionResult = reason ?? "Included by the current rules. Items inside a folder can have their own skip rules."
                }
            } catch {
                if !Task.isCancelled { inspectionResult = error.localizedDescription }
            }
        }
        .task(id: c.state.settings.enginePathOverride) {
            engineVersion = (try? await c.engine?.restic.version()) ?? ""
        }
    }

    /// Categories in the order the rules list them, with the user's own rules last.
    private var ruleCategories: [String] {
        var seen: [String] = []
        for r in c.state.settings.rules where !seen.contains(r.category) { seen.append(r.category) }
        return seen.filter { $0 != ExcludeRule.defaultCategory } + seen.filter { $0 == ExcludeRule.defaultCategory }
    }

    /// Looks the rule up by id on every read and write, so the toggle stays on the right rule when the list changes.
    private func ruleBinding(_ id: ExcludeRule.ID) -> Binding<Bool> {
        Binding(
            get: { c.state.settings.rules.first { $0.id == id }?.enabled ?? false },
            set: { on in
                c.updateSettings { s in
                    if let i = s.rules.firstIndex(where: { $0.id == id }) { s.rules[i].enabled = on }
                }
            })
    }

    /// On when every rule in the category is on, off when none is, and a switch for the whole group.
    private func categoryBinding(_ category: String) -> Binding<Bool> {
        Binding(
            get: { c.state.settings.rules.filter { $0.category == category }.contains { $0.enabled } },
            set: { on in
                c.updateSettings { s in
                    for i in s.rules.indices where s.rules[i].category == category { s.rules[i].enabled = on }
                }
            })
    }

    private func displayPath(_ p: String) -> String {
        p.hasPrefix(NSHomeDirectory()) ? "~" + p.dropFirst(NSHomeDirectory().count) : p
    }

    private struct Inspection: Equatable {
        let path: String?
        let settings: BackupSettings
    }

    private func chooseItem(_ done: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.resolvesAliases = false
        panel.showsHiddenFiles = true
        panel.prompt = "Choose"
        if panel.runModal() == .OK, let url = panel.url { done(url.path) }
    }

    private func addFolder(_ done: (String) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let u = panel.url { done(u.path) }
    }

    // MARK: Retention

    enum RetentionPreset: String, CaseIterable, Identifiable {
        case standard, long, short, custom
        var id: String { rawValue }
        var title: String {
            switch self {
            case .standard: "Standard"
            case .long: "A long time"
            case .short: "Less, to save space"
            case .custom: "Custom"
            }
        }
        var retention: Retention? {
            switch self {
            case .standard: Retention()
            case .long: Retention(hourly: 24, daily: 60, weekly: 26, monthly: 24, yearly: 5)
            case .short: Retention(hourly: 0, daily: 7, weekly: 4, monthly: 6, yearly: 0)
            case .custom: nil
            }
        }
    }

    private var retentionBinding: Binding<RetentionPreset> {
        Binding(
            get: { RetentionPreset.allCases.first { $0.retention == c.state.settings.retention } ?? .custom },
            set: { p in if let r = p.retention { c.updateSettings { $0.retention = r } } })
    }

    private var scheduleDescription: String {
        c.state.settings.intervalMinutes == 0
            ? "Disks back up when you plug them in. Servers only back up when you click Back Up."
            : "Runs while a disk is connected or a server can be reached. Disks also back up when you plug them in."
    }

    private var retentionDescription: String {
        let r = c.state.settings.retention
        var parts: [String] = []
        if r.hourly > 0 { parts.append("hourly for \(r.hourly) hours") }
        if r.daily > 0 { parts.append("daily for \(r.daily) days") }
        if r.weekly > 0 { parts.append("weekly for \(r.weekly) weeks") }
        if r.monthly > 0 { parts.append("monthly for \(r.monthly) months") }
        if r.yearly > 0 { parts.append("yearly for \(r.yearly) years") }
        return "Keeps backups " + parts.joined(separator: ", ") + ". Older ones are removed to free space."
    }
}

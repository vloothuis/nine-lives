import SwiftUI
import NineLivesCore
import ResticKit

/// Lists ways to free space on a full backup disk or server. Nothing is removed before the user confirms.
struct FreeSpaceSheet: View {
    @Environment(BackupCoordinator.self) private var c
    @Environment(\.dismiss) private var dismiss
    let disk: KnownDisk
    @State private var plan: CleanUpPlan?
    @State private var selected: CleanUpChoice.Kind?
    @State private var error: String?
    @State private var removing = false
    @State private var freed: Int64?

    private var choice: CleanUpChoice? { plan?.choices.first { $0.kind == selected } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Free up space on \(disk.name)").font(.title3.weight(.semibold))
            content
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            buttons
        }
        .padding(24)
        .frame(width: 500)
        .interactiveDismissDisabled(removing)
        .task { await load() }
    }

    @ViewBuilder private var content: some View {
        if let freed {
            Label("About \(Fmt.bytes(freed)) was freed.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            if c.hasRoom(disk) == false {
                Text("That is not enough for a new backup. Open Free Up Space again to remove more, or delete other files on \(disk.name).")
                    .foregroundStyle(.secondary)
            }
        } else if removing {
            ProgressView("Removing old backups. This can take a few minutes.").frame(maxWidth: .infinity)
        } else if let plan {
            if plan.choices.isEmpty {
                Text("There are no old backups to remove. Delete other files on \(disk.name), or use a larger disk.")
                    .foregroundStyle(.secondary)
            } else {
                Text("The newest backup always stays. Removed backups cannot be brought back.")
                    .foregroundStyle(.secondary)
                Picker("What to remove", selection: $selected) {
                    ForEach(plan.choices) { row($0).tag(Optional($0.kind)) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
                Text("To keep less history from now on, change History to keep in Settings.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        } else if error == nil {
            ProgressView("Looking for old backups…").frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder private var buttons: some View {
        HStack {
            Spacer()
            if freed != nil {
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Back Up Now") {
                    c.startBackup(diskID: disk.id, trigger: .manual)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!c.activity.isIdle || c.hasRoom(disk) == false)
            } else {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(removing)
                if let choice {
                    // Not the default button, so Return does not remove backups.
                    Button(Self.buttonTitle(choice), role: .destructive) { remove(choice) }
                        .disabled(removing || !c.activity.isIdle)
                }
            }
        }
    }

    private func row(_ choice: CleanUpChoice) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(Self.title(choice.kind)): frees \(Fmt.bytes(choice.bytesFreed))")
            Text(Self.detail(choice)).font(.callout).foregroundStyle(.secondary)
        }
        .padding(.bottom, 6)
    }

    static func title(_ kind: CleanUpChoice.Kind) -> String {
        switch kind {
        case .leftovers: "Only remove leftover data"
        case .historySetting: "Follow your history setting"
        case .shorterHistory: "Keep a shorter history"
        case .lastWeek: "Keep the last 7 days"
        case .newestOnly: "Keep only the newest backup"
        }
    }

    static func detail(_ choice: CleanUpChoice) -> String {
        guard let newest = choice.remove.first?.date, let oldest = choice.remove.last?.date else {
            return "An interrupted backup left this data behind. No backups are removed."
        }
        let others = choice.remove.filter { $0.host != Machine.backupHost }.count
        let day = { (d: Date) in d.formatted(date: .abbreviated, time: .omitted) }
        let range = day(oldest) == day(newest) ? "from \(day(oldest))" : "from \(day(oldest)) to \(day(newest))"
        return "Removes \(choice.remove.count) \(choice.remove.count == 1 ? "backup" : "backups") \(range), keeps \(choice.keeps)."
            + (others == 0 ? "" : " \(others) of the removed backups \(others == 1 ? "is" : "are") from another Mac.")
    }

    static func buttonTitle(_ choice: CleanUpChoice) -> String {
        switch choice.remove.count {
        case 0: "Remove Leftover Data"
        case 1: "Remove 1 Backup"
        case let n: "Remove \(n) Backups"
        }
    }

    private func load() async {
        do {
            let p = try await c.cleanUpPlan(for: disk)
            plan = p
            selected = p.recommended
        } catch is CancellationError {
        } catch { self.error = error.localizedDescription }
    }

    private func remove(_ choice: CleanUpChoice) {
        removing = true
        error = nil
        Task {
            defer { removing = false }
            do {
                try await c.cleanUp(choice, on: disk)
                freed = choice.bytesFreed
            } catch {
                self.error = error.localizedDescription
                // The list may be out of date now.
                plan = nil
                selected = nil
            }
        }
    }
}

import SwiftUI
import NineLivesCore

struct SkipTarget: Identifiable {
    let id: String
}

struct SkipItemSheet: View {
    @Environment(BackupCoordinator.self) private var c
    @Environment(\.dismiss) private var dismiss
    let target: SkipTarget
    @State private var selection: String?
    @State private var preview = ""

    var body: some View {
        let choices = c.state.settings.skipChoices(for: target.id)
        let path = selection ?? target.id
        let conflict = c.state.settings.skipConflict(for: path)
        VStack(alignment: .leading, spacing: 14) {
            Text("Skip in future backups").font(.title2.bold())
            if choices.isEmpty {
                Text("Choose an item inside a backup folder. You can change backup folders in Settings.")
            } else {
                Text("Choose the exact item or a parent folder. Skipping a folder skips everything inside it on all backup disks.")
                ScrollView {
                    Picker("Item to skip", selection: Binding(get: { path }, set: { selection = $0 })) {
                        ForEach(choices, id: \.self) { item in
                            Text(verbatim: (item as NSString).abbreviatingWithTildeInPath)
                                .fixedSize(horizontal: false, vertical: true).tag(item)
                        }
                    }
                    .labelsHidden().pickerStyle(.radioGroup)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                .frame(maxHeight: 230)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
                Text(verbatim: path).font(.callout.bold()).textSelection(.enabled)
                Text(conflict ?? preview).foregroundStyle(conflict == nil ? Color.secondary : .orange)
                Text("Existing snapshots are unchanged. Undo this in Settings → Skipped automatically → Your own choices.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Skip Item", role: .destructive) {
                    c.updateSettings { $0.skipItem(path) }
                    dismiss()
                }
                .disabled(!choices.contains(path) || conflict != nil)
            }
        }
        .padding(22).frame(width: 540)
        .task(id: path) {
            guard choices.contains(path) else { return }
            preview = "Checking this item…"
            let result = await Task.detached(priority: .userInitiated) { Self.describe(path) }.value
            if !Task.isCancelled { preview = result }
        }
    }

    nonisolated private static func describe(_ path: String) -> String {
        let fm = FileManager.default
        do {
            let attributes = try fm.attributesOfItem(atPath: path)
            guard attributes[.type] as? FileAttributeType == .typeDirectory else {
                return "Only this item will be skipped."
            }
            let count = try fm.contentsOfDirectory(atPath: path).count
            let items = count == 1 ? "1 item" : "\(count.formatted()) items"
            return "This folder contains \(items) at the top level, counting hidden items. All subfolders will be skipped too."
        } catch {
            return "This item is missing or inaccessible. The rule will still apply if it appears later."
        }
    }
}

import SwiftUI
import ResticKit
import NineLivesCore

/// Lists the different versions of one file or folder, newest first.
struct VersionsSheet: View {
    @Environment(BackupCoordinator.self) private var c
    @Environment(\.dismiss) private var dismiss
    let entry: CatalogEntry
    let disk: KnownDisk
    /// Gets the backup and the list it is from.
    let show: (ArchiveInfo, [ArchiveInfo]) -> Void
    let restore: (ItemVersion, RestoreTarget) -> Void
    @State private var archives: [ArchiveInfo] = []
    @State private var list: VersionList?
    @State private var selected: ItemVersion.ID?
    @State private var error: String?
    @State private var confirmOriginal = false

    private var version: ItemVersion? { list?.versions.first { $0.id == selected } }

    private func unreadable(_ list: VersionList) -> String {
        list.unreadable == 1 ? "1 backup" : "\(list.unreadable.formatted()) backups"
    }

    private var severalMacs: Bool { Set(list?.versions.map(\.newest.host) ?? []).count > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Versions of \(entry.name)").font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                Text(entry.originalPath).font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            content.frame(maxWidth: .infinity, minHeight: 240)
            buttons
        }
        .padding(24)
        .frame(width: 600)
        .task { await load() }
        .originalLocationDialog(isPresented: $confirmOriginal) { finish(.originalLocation($0)) }
    }

    @ViewBuilder private var content: some View {
        if let list, list.versions.isEmpty {
            ContentUnavailableView("No versions found", systemImage: "clock.arrow.circlepath",
                                   description: Text(list.unreadable > 0 ? "\(unreadable(list)) could not be read." : "No backup on this disk has this item."))
        } else if let list {
            Table(list.versions, selection: $selected) {
                TableColumn("Date Modified") { Text($0.item.modified?.formatted(date: .abbreviated, time: .shortened) ?? "Unknown") }
                    .width(150)
                TableColumn("Size") { Text($0.item.kind == .file ? Fmt.bytes($0.item.size) : Self.kind($0.item.kind)).foregroundStyle(.secondary) }
                    .width(80)
                if severalMacs {
                    TableColumn("Mac") { Text($0.newest.host ?? "Unknown").foregroundStyle(.secondary) }.width(100)
                }
                TableColumn("In Backups") { Text(Self.period($0)).foregroundStyle(.secondary) }
            }
            if list.unreadable > 0 {
                Label("\(unreadable(list)) could not be read, so versions may be missing.",
                      systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            }
        } else if let error {
            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        } else {
            ProgressView("Looking through the backups…")
        }
    }

    private var buttons: some View {
        HStack {
            Button("Show in Backup") {
                if let version { show(version.newest, archives) }
                dismiss()
            }
            .disabled(version == nil || !c.activity.isIdle)
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Menu("Restore To…") {
                Button("Choose Folder…") { if let url = chooseRestoreFolder() { finish(.folder(url)) } }
                Button("Original Location…") { confirmOriginal = true }
            }
            .fixedSize()
            .disabled(version == nil || !c.activity.isIdle)
            Button("Restore to Desktop") { finish(.folder(.desktopDirectory)) }
                .keyboardShortcut(.defaultAction)
                .disabled(version == nil || !c.activity.isIdle)
        }
    }

    static func kind(_ kind: SnapshotItem.Kind) -> String {
        switch kind {
        case .file: "File"
        case .dir: "Folder"
        case .symlink: "Link"
        case .other: "Other"
        }
    }

    static func period(_ v: ItemVersion) -> String {
        let day = { (a: ArchiveInfo) in a.date.formatted(date: .abbreviated, time: .shortened) }
        return v.backups == 1 ? day(v.newest) : "\(day(v.oldest)) to \(day(v.newest)), \(v.backups.formatted()) backups"
    }

    private func finish(_ target: RestoreTarget) {
        guard let version else { return }
        restore(version, target)
        dismiss()
    }

    private func load() async {
        do {
            // Backups can be made or removed while the window is open.
            archives = try await c.archives(for: disk)
            let found = try await c.versions(of: entry, in: archives, disk: disk)
            list = found
            selected = found.versions.first?.id
        } catch {
            guard !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }
}

extension View {
    /// Asks what to do with current files before items go back to their original location.
    func originalLocationDialog(isPresented: Binding<Bool>, action: @escaping (RestoreConflict) -> Void) -> some View {
        confirmationDialog("Put the items back where they were?", isPresented: isPresented) {
            Button("Keep Both") { action(.keepBoth) }
            Button("Replace Current Files", role: .destructive) { action(.replace) }
        } message: {
            Text("Keep Both gives a restored item another name when the current one still exists. Replace moves current files that differ to the Trash. Files that are not in the backup stay. An app or photo library is replaced as a whole.")
        }
    }
}

@MainActor func chooseRestoreFolder() -> URL? {
    let panel = NSOpenPanel()
    panel.canChooseDirectories = true
    panel.canChooseFiles = false
    panel.canCreateDirectories = true
    panel.prompt = "Restore Here"
    return panel.runModal() == .OK ? panel.url : nil
}

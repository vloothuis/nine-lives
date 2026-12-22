import SwiftUI
import UniformTypeIdentifiers
import ResticKit
import NineLivesCore

struct RestoreView: View {
    @Environment(BackupCoordinator.self) private var c
    @Environment(Navigation.self) private var nav

    /// The disk and backup the user picked. Changing either restarts the load.
    @State private var diskID: String?
    @State private var archiveID: String?
    @State private var archives: [ArchiveInfo] = []
    /// The disks the archive list was read for, so picking another backup does not read it again.
    @State private var archivesKey: DiskKey?
    @State private var archive: ArchiveInfo?
    @State private var catalog: Catalog?
    @State private var path = ""
    @State private var entries: [CatalogEntry] = []
    @State private var selection = Set<CatalogEntry.ID>()
    @State private var search = ""
    @State private var loading: String?
    @State private var loadedCount = 0
    @State private var error: String?
    @State private var confirmOriginal = false
    /// The item whose versions are shown.
    @State private var versionsOf: VersionsRequest?
    /// The item to select when the chosen backup has loaded.
    @State private var reveal: (archiveID: String, path: String)?

    private var connectedDisks: [KnownDisk] { c.state.disks.filter { c.isConnected($0) } }
    private var disk: KnownDisk? { connectedDisks.first { $0.id == diskID } ?? connectedDisks.first }
    private var selectedEntries: [CatalogEntry] { entries.filter { selection.contains($0.id) } }
    private var isRestoring: Bool { if case .restoring = c.activity { true } else { false } }
    private var isSearching: Bool { !search.trimmingCharacters(in: .whitespaces).isEmpty }

    private struct DiskKey: Equatable {
        var connected: [String]
        var disk: String?
    }

    /// Keeps the disk, because `disk` changes when another one is picked or connected.
    private struct VersionsRequest: Identifiable {
        var entry: CatalogEntry
        var disk: KnownDisk
        var id: String { entry.path }
    }

    private struct LoadKey: Equatable {
        var disk: DiskKey
        var archive: String?
    }

    private var loadKey: LoadKey {
        LoadKey(disk: DiskKey(connected: connectedDisks.map(\.id), disk: disk?.id), archive: archiveID)
    }

    var body: some View {
        Group {
            if connectedDisks.isEmpty {
                ContentUnavailableView("Connect a backup disk", systemImage: "externaldrive.badge.questionmark",
                                       description: Text("Plug in one of your backup disks to browse and restore files."))
            } else if let loading {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large)
                    Text(loading)
                    if loadedCount > 0 { Text("\(loadedCount.formatted()) items").foregroundStyle(.secondary) }
                    Text("This only takes long the first time.").font(.caption).foregroundStyle(.tertiary)
                }.frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if catalog != nil {
                browser
            } else if let error {
                ContentUnavailableView("Cannot read the backup", systemImage: "exclamationmark.triangle", description: Text(error))
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle("Restore")
        .searchable(text: $search, prompt: "Search the backup")
        .onChange(of: search) { reload() }
        .onAppear(perform: takeRequestedDisk)
        .onChange(of: nav.restoreDiskID, takeRequestedDisk)
        .task(id: loadKey) { await load(loadKey) }
        .originalLocationDialog(isPresented: $confirmOriginal) { restore(.originalLocation($0)) }
        .onChange(of: loadKey.disk) { versionsOf = nil }
        .sheet(item: $versionsOf) { request in
            VersionsSheet(entry: request.entry, disk: request.disk,
                          show: { show(request.entry, in: $0, of: $1) },
                          restore: { restore([$0.entry(at: request.entry.path)], from: $0.newest, on: request.disk, to: $1) })
        }
    }

    // MARK: Browser

    private var browser: some View {
        VStack(spacing: 0) {
            header
            Divider()
            Table(entries, selection: $selection) {
                TableColumn("Name") { e in
                    HStack(spacing: 6) {
                        Image(nsImage: icon(for: e)).resizable().frame(width: 18, height: 18).accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(e.name)
                            if isSearching {
                                Text("/" + (e.path.split(separator: "/").dropLast().joined(separator: "/")))
                                    .font(.caption2).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.head)
                            }
                        }
                    }
                }
                TableColumn("Date Modified") { e in
                    Text(e.modified?.formatted(date: .abbreviated, time: .shortened) ?? "").foregroundStyle(.secondary)
                }.width(150)
                TableColumn("Size") { e in
                    Text(e.isDirectory ? "" : Fmt.bytes(e.size)).foregroundStyle(.secondary)
                }.width(80)
            }
            .contextMenu(forSelectionType: CatalogEntry.ID.self) { ids in
                if ids.count == 1, c.canListVersions, let e = entries.first(where: { ids.contains($0.id) }) {
                    Button("Show Versions…") { showVersions(of: e) }.disabled(!c.activity.isIdle)
                }
                if let e = entries.first(where: { ids.contains($0.id) }), isSearching {
                    Button("Show in Folder") { search = ""; navigate(to: e.isDirectory ? e.path : parent(of: e.path)) }
                }
            } primaryAction: { ids in
                if let e = entries.first(where: { ids.contains($0.id) }), e.isDirectory {
                    search = ""
                    navigate(to: e.path)
                }
            }
            Divider()
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            if connectedDisks.count > 1 {
                Picker("Disk", selection: Binding(get: { disk?.id ?? "" }, set: { pick(disk: $0) })) {
                    ForEach(connectedDisks) { Text($0.name).tag($0.id) }
                }.labelsHidden().frame(width: 150).disabled(isRestoring)
            }
            Picker("Backup from", selection: Binding(get: { archive?.id ?? "" }, set: { id in
                archiveID = id
            })) {
                ForEach(archives) { Text($0.date.formatted(date: .abbreviated, time: .shortened)).tag($0.id) }
            }.frame(width: 260).disabled(isRestoring)
            Divider().frame(height: 18)
            breadcrumb
            Spacer()
        }
        .padding(10)
    }

    private var breadcrumb: some View {
        let parts = path.split(separator: "/").map(String.init)
        return HStack(spacing: 4) {
            Button("Top of the Backup", systemImage: "externaldrive") { search = ""; navigate(to: "") }
                .labelStyle(.iconOnly).buttonStyle(.plain)
            ForEach(Array(parts.enumerated()), id: \.offset) { i, part in
                Image(systemName: "chevron.right").font(.caption2).foregroundStyle(.tertiary).accessibilityHidden(true)
                Button(part) { search = ""; navigate(to: parts[...i].joined(separator: "/")) }.buttonStyle(.plain)
            }
        }.lineLimit(1)
    }

    private var footer: some View {
        HStack {
            if case .restoring(let progress) = c.activity {
                RestoreProgressBar(progress: progress)
            } else if let outcome = c.lastRestore {
                RestoreOutcomeView(outcome: outcome)
            } else if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(2)
            } else {
                Text(selection.isEmpty ? "Select files or folders to restore" : "\(selection.count) selected")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if c.canListVersions {
                Button("Show Versions…") { if let e = selectedEntries.first { showVersions(of: e) } }
                    .disabled(selectedEntries.count != 1 || !c.activity.isIdle)
                    .help("List the different versions of the selected file or folder")
            }
            Menu("Restore To…") {
                Button("Choose Folder…") { if let url = chooseRestoreFolder() { restore(.folder(url)) } }
                Button("Original Location…") { confirmOriginal = true }
            }
            .fixedSize()
            .disabled(selection.isEmpty || !c.activity.isIdle)
            Button("Restore to Desktop") {
                restore(.folder(.desktopDirectory))
            }
            .buttonStyle(.borderedProminent)
            .disabled(selection.isEmpty || !c.activity.isIdle)
        }
        .padding(10)
    }

    private func icon(for e: CatalogEntry) -> NSImage {
        if e.isDirectory { return NSWorkspace.shared.icon(for: .folder) }
        let type = UTType(filenameExtension: (e.name as NSString).pathExtension) ?? .data
        return NSWorkspace.shared.icon(for: type)
    }

    // MARK: Loading

    private func parent(of p: String) -> String {
        p.split(separator: "/").dropLast().joined(separator: "/")
    }

    private func navigate(to newPath: String) {
        path = newPath
        selection = []
        reload()
    }

    private func reload() {
        guard let catalog else { return }
        error = nil
        entries = isSearching ? catalog.search(search.trimmingCharacters(in: .whitespaces)) : catalog.children(of: path)
    }

    /// Shows the disk whose readme the user opened in Finder.
    private func takeRequestedDisk() {
        guard let id = nav.restoreDiskID else { return }
        nav.restoreDiskID = nil
        pick(disk: id)
    }

    private func pick(disk id: String) {
        guard id != disk?.id else { return }
        diskID = id
        archiveID = nil
    }

    /// Reads the archive list when the disks changed, then the chosen backup's contents.
    /// A newer load cancels this one; a cancelled load leaves the state to the newer one.
    private func load(_ key: LoadKey) async {
        error = nil
        catalog = nil
        guard let disk else { loading = nil; return }
        do {
            if archivesKey != key.disk {
                loading = "Reading the list of backups…"
                // The list of versions can still be stopping when the disks change.
                while !c.activity.isIdle { try await Task.sleep(for: .milliseconds(200)) }
                let list = try await c.archives(for: disk)
                try Task.checkCancellation()
                archives = list
                archivesKey = key.disk
            }
            guard let chosen = archives.first(where: { $0.id == key.archive }) ?? archives.first else {
                loading = nil
                error = "This disk has no backups yet."
                return
            }
            archive = chosen
            loading = "Reading the contents of this backup…"
            loadedCount = 0
            let counter = ProgressCounter { n in
                Task { @MainActor in if loadKey == key { loadedCount = n } }
            }
            let read = try await c.catalog(for: chosen, disk: disk) { counter.report($0) }
            try Task.checkCancellation()
            catalog = read
            loading = nil
            search = ""
            let home = String(NSHomeDirectory().dropFirst())
            // Another backup can load instead, for example when the disk went away.
            let target = reveal
            reveal = nil
            if let target, target.archiveID == chosen.id {
                select(target.path)
            } else {
                navigate(to: read.entry(at: home) != nil ? home : "")
            }
        } catch {
            guard !Task.isCancelled else { return }
            loading = nil
            reveal = nil
            self.error = error.localizedDescription
        }
    }

    // MARK: Restoring

    private func showVersions(of entry: CatalogEntry) {
        guard let disk else { return }
        versionsOf = VersionsRequest(entry: entry, disk: disk)
    }

    /// Opens a backup at an item. `list` is newer than the list the window has.
    private func show(_ entry: CatalogEntry, in chosen: ArchiveInfo, of list: [ArchiveInfo]) {
        archives = list
        search = ""
        if chosen.id == archive?.id { select(entry.path) } else {
            reveal = (chosen.id, entry.path)
            archiveID = chosen.id
        }
    }

    private func select(_ item: String) {
        navigate(to: parent(of: item))
        selection = [item]
    }

    private func restore(_ target: RestoreTarget) {
        guard let disk, let archive else { return }
        restore(selectedEntries, from: archive, on: disk, to: target)
    }

    private func restore(_ items: [CatalogEntry], from archive: ArchiveInfo, on disk: KnownDisk, to target: RestoreTarget) {
        error = nil
        Task { await c.restore(entries: items, from: archive, disk: disk, target: target) }
    }
}

/// Throttles progress callbacks from a background thread.
final class ProgressCounter: @unchecked Sendable {
    private var last = 0
    private let sink: (Int) -> Void
    init(_ sink: @escaping (Int) -> Void) { self.sink = sink }
    func report(_ n: Int) {
        if n - last >= 5000 { last = n; sink(n) }
    }
}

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
    @State private var restored: RestoreResult?
    @State private var confirmOriginal = false

    private var connectedDisks: [KnownDisk] { c.state.disks.filter { c.isConnected($0) } }
    private var disk: KnownDisk? { connectedDisks.first { $0.id == diskID } ?? connectedDisks.first }
    private var selectedEntries: [CatalogEntry] { entries.filter { selection.contains($0.id) } }
    private var isRestoring: Bool { if case .restoring = c.activity { true } else { false } }
    private var isSearching: Bool { !search.trimmingCharacters(in: .whitespaces).isEmpty }

    private struct DiskKey: Equatable {
        var connected: [String]
        var disk: String?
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
        .confirmationDialog("Put the items back where they were?", isPresented: $confirmOriginal) {
            Button("Keep Both") { restore(.originalLocation(.keepBoth)) }
            Button("Replace Current Files", role: .destructive) { restore(.originalLocation(.replace)) }
        } message: {
            Text("Keep Both gives a restored item another name when the current one still exists. Replace moves current files that differ to the Trash. Files that are not in the backup stay.")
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
            } else if let restored {
                RestoreResultView(result: restored)
            } else if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(2)
            } else {
                Text(selection.isEmpty ? "Select files or folders to restore" : "\(selection.count) selected")
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Menu("Restore To…") {
                Button("Choose Folder…") { chooseFolder() }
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
        restored = nil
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
        restored = nil
        error = nil
        catalog = nil
        guard let disk else { loading = nil; return }
        do {
            if archivesKey != key.disk {
                loading = "Reading the list of backups…"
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
            navigate(to: read.entry(at: home) != nil ? home : "")
        } catch {
            guard !Task.isCancelled else { return }
            loading = nil
            self.error = error.localizedDescription
        }
    }

    // MARK: Restoring

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Restore Here"
        if panel.runModal() == .OK, let url = panel.url { restore(.folder(url)) }
    }

    private func restore(_ target: RestoreTarget) {
        guard let disk, let archive else { return }
        let items = selectedEntries
        restored = nil
        error = nil
        Task {
            do {
                restored = try await c.restore(entries: items, from: archive, disk: disk, target: target)
            } catch is CancellationError {
                error = "Stopped. Nothing was changed."
            } catch {
                self.error = error.localizedDescription
            }
        }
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

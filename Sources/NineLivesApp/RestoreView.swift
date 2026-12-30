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
    @State private var session: RestoreBrowser?
    @State private var sessionDiskID: String?
    @State private var path = String(NSHomeDirectory().dropFirst())
    @State private var stopped = false
    @State private var revision = 0
    @State private var limited = false
    @State private var notice: String?
    @State private var suggestions: [String] = []
    @State private var displayedSnapshot: String?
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

    private var disk: KnownDisk? {
        c.state.disks.first { $0.id == diskID } ?? c.state.disks.first { c.isConnected($0) } ?? c.state.disks.first
    }
    private var archive: ArchiveInfo? {
        guard sessionDiskID == disk?.id else { return nil }
        return archives.first { $0.id == archiveID } ?? archives.first
    }
    private var selectedEntries: [CatalogEntry] { entries.filter { selection.contains($0.id) } }
    private var isRestoring: Bool { if case .restoring = c.activity { true } else { false } }
    private var isSearching: Bool { !loadKey.query.isEmpty }

    /// Keeps the disk, because `disk` changes when another one is picked or connected.
    private struct VersionsRequest: Identifiable {
        var entry: CatalogEntry
        var disk: KnownDisk
        var id: String { entry.path }
    }

    private struct LoadKey: Equatable {
        var disk: String?
        var connected: Bool
        var archive: String?
        var path: String
        var query: String
        var revision: Int
        var stopped: Bool
    }

    private var loadKey: LoadKey {
        LoadKey(disk: disk?.id, connected: disk.map { c.isConnected($0) } ?? false,
                archive: archiveID, path: path, query: search.trimmingCharacters(in: .whitespacesAndNewlines),
                revision: revision, stopped: stopped)
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if let disk, !c.isConnected(disk) {
                ContentUnavailableView("Connect " + disk.name, systemImage: "externaldrive.badge.questionmark",
                    description: Text(disk.isRemote ? "Connect to the network or choose another location." : "Plug in this disk or choose another location."))
            } else if disk == nil {
                ContentUnavailableView("No backup locations", systemImage: "externaldrive")
            } else {
                if let loading {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(loading)
                        if loadedCount > 0 { Text("\(loadedCount.formatted()) items checked").foregroundStyle(.secondary) }
                        Spacer()
                        Button("Stop") { stopped = true }
                    }.padding(10)
                }
                if let notice {
                    Text(notice).foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading).padding(10)
                }
                if let error {
                    ContentUnavailableView {
                        Label("Cannot read the backup", systemImage: "exclamationmark.triangle")
                    } description: { Text(error) } actions: { Button("Try Again", action: refresh) }
                } else if stopped && entries.isEmpty {
                    ContentUnavailableView {
                        Label("Stopped", systemImage: "stop.circle")
                    } actions: { Button("Try Again", action: refresh) }
                } else {
                    browser
                }
            }
        }
        .navigationTitle("Restore")
        .searchable(text: $search, prompt: "Search this backup")
        .onChange(of: search) { stopped = false }
        .onAppear {
            takeRequestedDisk()
            if diskID == nil { diskID = disk?.id }
        }
        .onDisappear { session?.close(); session = nil; sessionDiskID = nil; archives = []; entries = [] }
        .onChange(of: nav.restoreDiskID, takeRequestedDisk)
        .task(id: loadKey) { await load(loadKey) }
        .task(id: loadKey) {
            suggestions = []
            let key = loadKey
            guard !key.stopped, !key.query.isEmpty, let id = archive?.id else { return }
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            let paths = await c.folderSuggestions(snapshot: id, query: key.query)
            if !Task.isCancelled && key == loadKey { suggestions = paths }
        }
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
            if limited { Text("First 300 matches. Refine the search to see others.").font(.callout).padding(5) }
            if stopped { Text("Search stopped. Results are incomplete.").font(.callout).padding(5) }
            footer
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Location", selection: Binding(get: { disk?.id ?? "" }, set: pick)) {
                    if c.state.disks.isEmpty { Text("None").tag("") }
                    ForEach(c.state.disks) { location in
                        Text(location.name + (c.isConnected(location) ? "" : " (offline)")).tag(location.id)
                    }
                }.disabled(isRestoring)
                Picker("Backup from", selection: Binding(get: { archive?.id ?? "" }, set: { id in
                    stopped = false
                    selection = []
                    archiveID = id
                })) {
                    if archive == nil { Text("Choose a backup").tag("") }
                    if sessionDiskID == disk?.id {
                        ForEach(archives) { Text($0.date.formatted(date: .abbreviated, time: .shortened)).tag($0.id) }
                    }
                }.disabled(isRestoring || archive == nil)
                Button("Refresh", systemImage: "arrow.clockwise", action: refresh)
                    .labelStyle(.iconOnly).disabled(isRestoring || !loadKey.connected)
            }
            if archive != nil {
                HStack {
                    ScrollView(.horizontal) { breadcrumb }
                    if !suggestions.isEmpty && isSearching {
                        Menu("Matching folders") {
                            ForEach(suggestions, id: \.self) { path in
                                Button("/" + path) { search = ""; navigate(to: path) }
                            }
                        }.fixedSize()
                    }
                }
            }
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
            } else if !c.activity.isIdle {
                Text("Browsing is available. Restore when the current operation finishes.").foregroundStyle(.secondary)
            } else if isSearching && loading == nil && entries.isEmpty {
                Text("No matching items").foregroundStyle(.secondary)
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
        stopped = false
        notice = nil
        path = newPath
        selection = []
    }

    private func takeRequestedDisk() {
        guard let id = nav.restoreDiskID else { return }
        nav.restoreDiskID = nil
        pick(disk: id)
    }

    private func refresh() {
        session?.close()
        session = nil
        sessionDiskID = nil
        notice = nil
        archives = []
        selection = []
        entries = []
        stopped = false
        revision += 1
    }

    private func pick(disk id: String) {
        diskID = id
        archiveID = nil
        search = ""
        path = String(NSHomeDirectory().dropFirst())
        reveal = nil
        refresh()
    }

    private func load(_ key: LoadKey) async {
        guard key == loadKey else { return }
        loading = nil
        guard !key.stopped else { return }
        entries = []
        selection = []
        error = nil
        if !key.path.isEmpty { notice = nil }
        limited = false
        loadedCount = 0
        guard let disk, key.connected else {
            session?.close()
            session = nil
            sessionDiskID = nil
            archives = []
            return
        }
        do {
            if sessionDiskID != disk.id || session == nil {
                loading = "Reading backups on " + disk.name + "…"
                let opened = try await c.openBrowser(for: disk)
                try Task.checkCancellation()
                let list = try await opened.archives()
                try Task.checkCancellation()
                guard key == loadKey else { return }
                session = opened
                sessionDiskID = disk.id
                archives = list
            }
            guard let archive, let session else {
                loading = nil
                error = "No backups found on " + disk.name + "."
                return
            }
            displayedSnapshot = archive.id
            if !key.query.isEmpty { try await Task.sleep(for: .milliseconds(300)) }
            loading = key.query.isEmpty ? "Reading folder on " + disk.name + "…" : "Searching " + disk.name + "…"
            let result = try await session.read(snapshot: archive.id, path: key.path, query: key.query) { page in
                await MainActor.run {
                    guard key == loadKey, !Task.isCancelled else { return }
                    entries = page.entries
                    loadedCount = page.scanned
                }
            }
            try Task.checkCancellation()
            guard key == loadKey else { return }
            if result.missing && !path.isEmpty {
                reveal = nil
                notice = "This folder is absent from the selected backup. Showing the top level."
                path = ""
                return
            }
            entries = result.entries
            limited = result.limited
            loading = nil
            if let target = reveal, target.archiveID == archive.id {
                selection = [target.path]
            }
            reveal = nil
        } catch {
            guard !Task.isCancelled, key == loadKey else { return }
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
        archiveID = chosen.id
        reveal = (chosen.id, entry.path)
        navigate(to: parent(of: entry.path))
        revision += 1
    }

    private func restore(_ target: RestoreTarget) {
        guard let disk, let archive, archive.id == displayedSnapshot else { return }
        restore(selectedEntries, from: archive, on: disk, to: target)
    }

    private func restore(_ items: [CatalogEntry], from archive: ArchiveInfo, on disk: KnownDisk, to target: RestoreTarget) {
        error = nil
        Task { await c.restore(entries: items, from: archive, disk: disk, target: target) }
    }
}

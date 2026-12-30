import SwiftUI
import NineLivesCore

struct OverviewView: View {
    @Environment(BackupCoordinator.self) private var c
    @Environment(\.openWindow) private var openWindow
    @State private var showAddDisk = false
    @State private var collapsedGroups: Set<String> = []

    @State private var freeing: KnownDisk?
    /// The disk whose card is outlined for a moment after Show Disk.
    @State private var highlighted: String?

    var body: some View {
        let notices = c.notices
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if !notices.isEmpty {
                        NoticeBar(notices: notices, showDisk: { show($0, proxy) }, freeSpace: { freeing = $0 })
                    }
                    statusCard(allClear: notices.isEmpty)
                    if !c.optionalFindings.isEmpty { optionalCard }
                    if case .working(let text) = c.activity {
                        Card { HStack { ProgressView().controlSize(.small); Text(text) } }
                    }
                    if case .restoring(let progress) = c.activity {
                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Restoring files").font(.headline)
                                RestoreProgressBar(progress: progress)
                            }
                        }
                    }
                    if let outcome = c.lastRestore {
                        Card {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Latest restore").font(.headline)
                                RestoreOutcomeView(outcome: outcome)
                            }
                        }
                    }
                    if !c.state.disks.isEmpty { DisksSection(highlighted: highlighted, freeing: $freeing) }
                }
                .padding(24)
            }
        }
        .safeAreaInset(edge: .top, spacing: 0) {
            if Updates.shared.restart.isPending {
                UpdateRestartNotice()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 24).padding(.vertical, 12)
                    .background(Color.accentColor.opacity(0.08))
            }
        }
        .navigationTitle("Nine Lives")
        .toolbar {
            ToolbarItemGroup {
                Button("Restore Files", systemImage: "clock.arrow.circlepath", action: openRestore)
                    .help("Browse your backups and restore files")
                Button("Activity", systemImage: "list.bullet.rectangle", action: openActivity)
                    .help("Show past backups and checks")
                Button("Add Disk", systemImage: "plus") { showAddDisk = true }
                    .help("Add a backup disk or server")
            }
        }
        .sheet(isPresented: $showAddDisk) { AddDiskSheet() }
        .sheet(item: $freeing) { disk in FreeSpaceSheet(disk: disk) }
    }

    private func openRestore() { openWindow(id: WindowID.restore) }
    private func openActivity() { openWindow(id: WindowID.activity) }

    private func show(_ id: String, _ proxy: ScrollViewProxy) {
        withAnimation {
            proxy.scrollTo(id, anchor: .top)
            highlighted = id
        }
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            withAnimation { if highlighted == id { highlighted = nil } }
        }
    }

    /// Says how recent the last backup is. The check mark also needs an empty notice bar.
    private func statusCard(allClear: Bool) -> some View {
        let fresh = c.staleness == .fresh
        return Card {
            HStack(spacing: 16) {
                Group {
                    if c.state.disks.isEmpty {
                        Image(systemName: "externaldrive.badge.plus").foregroundStyle(.secondary)
                    } else if allClear && fresh {
                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    } else {
                        Image(systemName: "clock").foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 36)).frame(width: 48).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    if c.state.disks.isEmpty {
                        Text(statusTitle(.needsSetup)).font(.title2.weight(.semibold))
                        Text("Use a USB disk. Nine Lives does the rest.").foregroundStyle(.secondary)
                    } else if let last = c.latestSuccess {
                        if allClear && fresh {
                            Text(statusTitle(.ok)).font(.title2.weight(.semibold))
                            HStack(spacing: 3) { Text("Last backup"); RelativeDateText(date: last) }.foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 5) { Text("Last backup"); RelativeDateText(date: last) }.font(.title2.weight(.semibold))
                        }
                    } else {
                        Text("No backup yet").font(.title2.weight(.semibold))
                    }
                }
                Spacer()
                if c.state.disks.isEmpty {
                    Button("Add Disk…") { showAddDisk = true }.buttonStyle(.borderedProminent).controlSize(.large)
                }
            }
        }
    }

    private var optionalCard: some View {
        Card {
            VStack(alignment: .leading, spacing: 12) {
                Text("Large items are not backed up yet").font(.headline)
                Text("Choose for a whole kind, or open it to choose per item. You can change this later in Settings.")
                    .font(.callout).foregroundStyle(.secondary)
                ForEach(c.optionalFindings) { f in
                    Divider()
                    optionalGroup(f)
                }
            }
        }
    }

    @ViewBuilder private func optionalGroup(_ f: OptionalFinding) -> some View {
        let sizeText = Fmt.bytes(f.size)
        if f.items.count == 1, let item = f.items.first {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(f.title).fontWeight(.medium)
                    Text("\(displayPath(item.path)), \(sizeText)").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                Button("Skip") { c.answerOptional(f, backUp: false) }
                Button("Back Up") { c.answerOptional(f, backUp: true) }.buttonStyle(.borderedProminent)
            }
        } else {
            DisclosureGroup(isExpanded: Binding(get: { !collapsedGroups.contains(f.id) },
                                                set: { open in
                                                    if open { collapsedGroups.remove(f.id) } else { collapsedGroups.insert(f.id) }
                                                })) {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(f.items) { item in
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(URL(fileURLWithPath: item.path).lastPathComponent)
                                Text("\(displayPath(item.path)), \(Fmt.bytes(item.size))")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer()
                            Button("Skip") { c.answerOptional(item, in: f, backUp: false) }.controlSize(.small)
                            Button("Back Up") { c.answerOptional(item, in: f, backUp: true) }.controlSize(.small)
                        }
                    }
                }
                .padding(.top, 6)
            } label: {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(f.title).fontWeight(.medium)
                        Text("\(f.items.count) items, \(sizeText)").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Skip All") { c.answerOptional(f, backUp: false) }
                    Button("Back Up All") { c.answerOptional(f, backUp: true) }.buttonStyle(.borderedProminent)
                }
            }
        }
    }

    private func displayPath(_ p: String) -> String {
        p.hasPrefix(NSHomeDirectory()) ? "~" + p.dropFirst(NSHomeDirectory().count) : p
    }
}

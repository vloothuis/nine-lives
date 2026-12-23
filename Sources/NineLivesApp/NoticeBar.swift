import SwiftUI
import NineLivesCore

/// What the user has to do, one line per problem. A line goes away when its problem is solved.
struct NoticeBar: View {
    @Environment(BackupCoordinator.self) private var c
    @Environment(\.openSettings) private var openSettings
    let notices: [Notice]
    let showDisk: (String) -> Void
    let freeSpace: (KnownDisk) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(notices) { n in
                if n.id != notices.first?.id { Divider() }
                row(n)
            }
        }
        .padding(.horizontal, 16)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        .overlay { RoundedRectangle(cornerRadius: 12).strokeBorder(tint.opacity(0.35)) }
    }

    private var tint: Color { notices.contains(where: \.isSevere) ? .red : .orange }

    private func row(_ n: Notice) -> some View {
        HStack(spacing: 12) {
            Image(systemName: n.isSevere ? "xmark.octagon.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(n.isSevere ? .red : .orange)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: n.title).fontWeight(.medium).lineLimit(2)
                if let text = n.text {
                    Text(verbatim: text).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer()
            if let action = n.action { button(action) }
        }
        .padding(.vertical, 10)
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private func button(_ action: Notice.Action) -> some View {
        let canRun = c.activity.isIdle && c.engineAvailable
        switch action {
        case .openSettings:
            Button("Open Settings") { openSettings() }
        case .openFullDiskAccess:
            Button("Open Settings") { Permissions.openFullDiskAccessSettings() }
        case .showDisk(let id):
            Button("Show Disk") { showDisk(id) }
        case .freeSpace(let id):
            Button("Free Up Space…") { if let d = c.disk(id) { freeSpace(d) } }.disabled(!canRun)
        case .backUp(let id):
            Button("Back Up Now") { c.startBackup(diskID: id, trigger: .manual) }.disabled(!canRun)
        }
    }
}

import SwiftUI
import NineLivesCore

/// One line about a disk's latest backup. Clicking it opens that backup in Activity.
struct DiskAlertLine: View {
    @Environment(Navigation.self) private var navigation
    @Environment(\.openWindow) private var openWindow
    let alert: BackupCoordinator.DiskAlert
    /// Leaves out the date and the reason, for the menu bar.
    var compact = false

    var body: some View {
        Button {
            navigation.activityRecordID = alert.recordID
            openWindow(id: WindowID.activity)
            NSApp.activate()
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: symbol)
                    Text(title)
                    Image(systemName: "chevron.right").imageScale(.small).accessibilityHidden(true)
                }
                .foregroundStyle(color)
                if !compact, case .failed(let reason?) = alert.kind {
                    Text(reason).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.leading)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Show this backup in Activity")
    }

    private var title: String {
        switch alert.kind {
        case .failed:
            compact ? "Last backup failed"
                    : "Last backup failed, \(alert.date.formatted(date: .abbreviated, time: .shortened))"
        case .notes(let n): n == 1 ? "1 note to review" : "\(n) notes to review"
        }
    }

    private var symbol: String {
        if case .failed = alert.kind { "xmark.octagon.fill" } else { "exclamationmark.triangle.fill" }
    }

    private var color: Color {
        if case .failed = alert.kind { .red } else { .orange }
    }
}

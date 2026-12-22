import SwiftUI
import NineLivesCore

/// The progress of a running restore, with a Stop button while stopping changes nothing yet.
struct RestoreProgressBar: View {
    @Environment(BackupCoordinator.self) private var c
    let progress: RestoreProgress

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                if let f = progress.fraction { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                Text(text).font(.caption).foregroundStyle(.secondary)
            }
            Button("Stop") { c.cancelCurrent() }
                .disabled(progress.placing)
                .help("Stop the restore. Your current files stay as they are.")
        }
    }

    private var text: String {
        if progress.placing { return "Putting the items in place…" }
        if progress.bytesTotal == 0 { return "Preparing to restore…" }
        return "Restored \(Fmt.bytes(progress.bytesDone)) of \(Fmt.bytes(progress.bytesTotal))"
    }
}

/// How the latest restore ended, with a button to dismiss it.
struct RestoreOutcomeView: View {
    @Environment(BackupCoordinator.self) private var c
    let outcome: RestoreOutcome

    var body: some View {
        HStack {
            switch outcome {
            case .finished(let result): RestoreResultView(result: result)
            case .failed(let text):
                Label(text, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.red).lineLimit(2)
            }
            Button("Dismiss", systemImage: "xmark.circle.fill") { c.dismissLastRestore() }
                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(.secondary)
                .help("Hide this message")
        }
    }
}

/// What a finished restore did, and what it could not do.
struct RestoreResultView: View {
    let result: RestoreResult
    @State private var showProblems = false

    var body: some View {
        HStack {
            if result.problems.isEmpty {
                Label("Restored", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else {
                Label(problemText, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                Button("Show Problems") { showProblems = true }
                    .popover(isPresented: $showProblems) { problems }
            }
            if let url = result.location { Button("Show in Finder") { revealInFinder(url) } }
            if let left = result.replacedLeft.first {
                Button("Show Replaced Files") { revealInFinder(left) }
                    .help("The replaced files could not be moved to the Trash.")
            } else if result.replaced > 0 {
                Text("Replaced files are in the Trash.").font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var problemText: String {
        let n = result.problems.count
        let items = n == 1 ? "1 problem" : "\(n.formatted()) problems"
        return result.location == nil ? "Not restored: \(items)" : "Restored with \(items)"
    }

    private var problems: some View {
        List(Array(result.problems.prefix(500).enumerated()), id: \.offset) { _, p in
            VStack(alignment: .leading, spacing: 2) {
                Text("/" + p.path).lineLimit(2).truncationMode(.middle)
                Text(p.reason).font(.caption).foregroundStyle(.secondary)
            }
            .textSelection(.enabled)
        }
        .frame(width: 460, height: 260)
    }
}

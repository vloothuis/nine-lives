import Observation

/// Keep the notice and Sparkle's deferred installation tied to the same callback.
@MainActor @Observable
public final class UpdateRestart {
    private var install: (() -> Void)?

    public init() {}

    public var isPending: Bool { install != nil }

    public func postponeIfBusy(_ activity: Activity, install: @escaping () -> Void) -> Bool {
        guard !activity.isIdle else { return false }
        self.install = install
        return true
    }

    public func message(during activity: Activity) -> String? {
        guard isPending else { return nil }
        switch activity {
        case .backingUp: return "Nine Lives will restart when your backup finishes."
        case .restoring: return "Nine Lives will restart when your restore finishes."
        case .verifying: return "Nine Lives will restart when the backup check finishes."
        case .working: return "Nine Lives will restart when the current task finishes."
        case .idle: return nil
        }
    }

    public func resumeIfIdle(_ activity: Activity) {
        guard activity.isIdle, let install else { return }
        self.install = nil
        install()
    }
}

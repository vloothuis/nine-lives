import Foundation

extension BackupSettings {
    /// Walk up lexically so vanished files still work and symlinks never change the rule.
    public func skipChoices(for path: String, home: String = NSHomeDirectory()) -> [String] {
        guard path.hasPrefix("/"), !path.contains("//"), !path.contains("\n"),
              !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              sources.contains(where: { ChangeTracker.isInside(path, $0) }) else { return [] }
        var result: [String] = []
        var item = path
        while item != "/", !item.isEmpty, !ChangeTracker.isInside(home, item),
              !sources.contains(where: { ChangeTracker.isInside($0, item) }) {
            result.append(item)
            item = (item as NSString).deletingLastPathComponent
        }
        return result
    }

    public func skipConflict(for path: String) -> String? {
        if importantFolders.contains(where: { ChangeTracker.isInside($0, path) }) {
            return "This includes an important folder. Stop watching it in Settings before skipping it."
        }
        if pathChoices.contains(where: {
            $0.value && (ChangeTracker.isInside($0.key, path) || ChangeTracker.isInside(path, $0.key))
        }) {
            return "This overlaps an item you chose to back up. Review your single-item choices in Settings first."
        }
        let patterns = excludePatterns()
        if patterns.contains(Self.escapePattern(path)) || PathSkipper(patterns: patterns).skips(path) {
            return "This item is already skipped."
        }
        return nil
    }

    public mutating func skipItem(_ path: String) {
        guard skipChoices(for: path).first == path, skipConflict(for: path) == nil else { return }
        let pattern = Self.escapePattern(path)
        if let i = rules.firstIndex(where: { !$0.builtIn && $0.kind == .absolute && $0.value == pattern }) {
            rules[i].enabled = true
        } else {
            rules.append(ExcludeRule(id: UUID().uuidString, title: (path as NSString).abbreviatingWithTildeInPath,
                                     detail: "Added by you", kind: .absolute, value: pattern, builtIn: false))
        }
    }
}

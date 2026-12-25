#if canImport(ExecRemote)
import ExecRemote
#endif

enum SessionTool {
    static let names = ToolCapability.allCases.flatMap(\.tools)
}

extension ToolPermissions {
    /// Keep queued edits only on rows the backend hasn't changed. A remembered
    /// approval takes precedence over an earlier selection on that same row.
    func mergingEdits(from base: Self, to edited: Self) -> Self {
        guard base != edited else { return self }
        if self == base { return edited }
        let local = base.disabled.symmetricDifference(edited.disabled).union(base.ask.symmetricDifference(edited.ask))
        let remote = base.disabled.symmetricDifference(disabled).union(base.ask.symmetricDifference(ask))
        let rows = ToolCapability.allCases.filter { !local.isDisjoint(with: $0.tools) && remote.isDisjoint(with: $0.tools) }
        return replacing(rows.flatMap(\.tools), with: edited)
    }
}

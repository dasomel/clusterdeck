import Foundation

/// Port of src/lib/deletePlan.ts. Pure rendering: the plan itself is sent back unchanged, never
/// rebuilt from this text (ADR-0012 D11).
enum DeletePlanText {
    private static func line(_ t: DeleteTarget) -> String {
        if t.provider == .vagrant {
            let dir = t.projectDir ?? "?", id = t.vagrantId ?? "?"
            return t.deleteKind == .prune
                ? "- \(t.name) (stale entry, \(dir), id \(id))"
                : "- \(t.name) (vagrant destroy in \(dir), id \(id))"
        }
        return "- \(t.name) (\(t.provider.rawValue))"
    }

    static func describe(_ plan: DeletePlan) -> String {
        var lines = plan.targets.map(line)
        if !plan.staleEntries.isEmpty {
            lines.append("")
            lines.append("This removes every stale Vagrant cache entry, not only the one above (vagrant global-status --prune):")
            lines.append(contentsOf: plan.staleEntries.map { "- \($0.machineName) (\($0.projectDir), id \($0.vagrantId))" })
        }
        return lines.joined(separator: "\n")
    }
}

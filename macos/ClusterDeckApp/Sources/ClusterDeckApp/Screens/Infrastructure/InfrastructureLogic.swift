import Foundation

/// Pure helpers behind the Infrastructure screen (filtering, eligibility, copy text).
/// Ports of the inline logic in src/screens/infrastructure/*.
enum InfrastructureLogic {
    static func machineCount(_ n: Int) -> String { "\(n) machine\(n == 1 ? "" : "s")" }

    /// Error text for status details (React used `String(err)`).
    static func errorText(_ error: Error) -> String {
        (error as? APIError)?.userMessage ?? String(describing: error)
    }

    /// Groups machines by environment (first-seen order) keeping only those matching `query`
    /// (name, environment, runtime, orchestrator or IP, case-insensitive).
    static func filteredGroups(_ machines: [Machine], query: String) -> [(environment: String, machines: [Machine])] {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        var order: [String] = []
        var map: [String: [Machine]] = [:]
        for m in machines {
            let hit = q.isEmpty
                || m.name.lowercased().contains(q)
                || m.environment.lowercased().contains(q)
                || m.runtime.lowercased().contains(q)
                || (m.orchestrator?.lowercased().contains(q) ?? false)
                || m.ips.contains { $0.contains(q) }
            guard hit else { continue }
            if map[m.environment] == nil { order.append(m.environment) }
            map[m.environment, default: []].append(m)
        }
        return order.map { ($0, map[$0] ?? []) }
    }

    /// "Set up cluster" is offered for live Vagrant/Colima environments.
    static func isEligible(_ machines: [Machine], live: Bool) -> Bool {
        live && machines.contains {
            $0.orchestrator == "vagrant" || $0.runtime == "colima"
                || $0.environment.lowercased().contains("vagrant") || $0.environment.lowercased().contains("colima")
        }
    }

    /// One machine the backend cannot delete makes the whole group non-deletable.
    static func isDeletable(_ machines: [Machine], live: Bool) -> Bool {
        live && machines.allSatisfy { $0.deleteKind != nil }
    }

    static func k8sDetected(_ machines: [Machine]) -> Bool {
        machines.contains {
            let k = $0.kubernetes.trimmingCharacters(in: .whitespaces).lowercased()
            return !k.isEmpty && !["none", "no", "unknown", "not detected"].contains(k)
        }
    }

    /// Reveals a filter hit hidden behind the representative's row.
    static func autoOpen(_ group: MachineGroup, query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        return !q.isEmpty && group.machines.dropFirst().contains { $0.name.lowercased().contains(q) }
    }

    static func groupSummary(_ names: [String], visible: Int = 2) -> String {
        let rest = names.count - visible
        return names.prefix(visible).joined(separator: ", ") + (rest > 0 ? " +\(rest)" : "")
    }

    static func earliestCreated(_ machines: [Machine]) -> Int64? {
        machines.reduce(nil) { (min: Int64?, m) in
            if let c = m.createdAt, min == nil || c < min! { return c }
            return min
        }
    }

    static func isRunning(_ status: String) -> Bool { status.lowercased() == "running" }

    static func lifecycleProvider(_ provider: String) -> LocalRuntimeLifecycleProvider? {
        // Vagrant is start-only (Doctor / banner), so it gets none of the panel's lifecycle or shell actions.
        LocalRuntimeLifecycleProvider(rawValue: provider.lowercased()).flatMap { $0 == .vagrant ? nil : $0 }
    }

    static func runtimeInfoText(_ host: DiscoveredLocalHost) -> String {
        let dash = Format.dash
        return [
            "Provider: \(host.provider)",
            "Name: \(host.instanceName)",
            "Status: \(host.status)",
            "Arch: \(host.arch ?? dash)",
            "CPU: \(host.cpus.map(String.init) ?? dash)",
            "Memory: \(Format.gib(host.memoryBytes.map(Double.init)))",
            "Disk: \(Format.gib(host.diskBytes.map(Double.init)))",
            "Runtime: \(host.runtime ?? dash)",
            "Address: \(host.address):\(host.port)",
            "Docker context: \(host.dockerContext ?? dash)",
            "Kube context: \(host.kubeContext ?? dash)",
        ].joined(separator: "\n")
    }
}

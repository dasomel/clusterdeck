import Foundation

/// Port of src/lib/groupMachines.ts.
struct MachineGroup: Sendable, Hashable, Identifiable {
    var key: String
    var machines: [Machine]
    var representative: Machine
    var id: String { key }
}

enum GroupMachines {
    /// Identity covers every displayed attribute except name/id/created_at.
    private static func identityKey(_ m: Machine) -> String {
        func n(_ d: Double?) -> String { d.map { "\($0)" } ?? "nil" }
        return [m.runtime, m.orchestrator ?? "nil", m.state, n(m.cpu), n(m.memoryGib), n(m.diskGib), n(m.diskUsedGib),
                m.ips.sorted().joined(separator: ","), m.kubernetes].joined(separator: "\u{1F}")
    }

    /// Collapses identical machines (call per environment); keeps first-seen order.
    static func groupIdentical(_ machines: [Machine]) -> [MachineGroup] {
        var order: [String] = []
        var groups: [String: MachineGroup] = [:]
        for m in machines {
            let key = identityKey(m)
            if groups[key] != nil {
                groups[key]!.machines.append(m)
            } else {
                order.append(key)
                groups[key] = MachineGroup(key: key, machines: [m], representative: m)
            }
        }
        return order.compactMap { groups[$0] }
    }
}

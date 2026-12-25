import Foundation

/// The core supports only start for `vagrant` (instance name = the profile's canonical project directory).
enum LocalRuntimeLifecycleProvider: String, Codable, Sendable, Hashable { case colima, lima, vagrant }

enum LocalRuntimeDeleteProvider: String, Codable, Sendable, Hashable { case colima, lima, vagrant }

struct LifecycleActionResult: Codable, Sendable, Hashable {
    var success: Bool
    var message: String
}

enum DeleteKind: String, Codable, Sendable, Hashable { case destroy, prune }

/// One thing a delete removes, as the backend planned it (ADR-0012 D11). `name` is the Colima/Lima
/// instance or the Vagrant machine name; the project dir and id are Vagrant only.
struct DeleteTarget: Codable, Sendable, Hashable {
    var provider: LocalRuntimeDeleteProvider
    var name: String
    var projectDir: String?
    var vagrantId: String?
    /// Vagrant destroy only: `index_uuid:provider:provider_id` of the local machine state (D15).
    var machineIdentity: String?
    var deleteKind: DeleteKind
}

/// A Vagrant cache entry that `global-status --prune` drops.
struct StaleEntry: Codable, Sendable, Hashable {
    var vagrantId: String
    var machineName: String
    var projectDir: String
}

/// The exact delete the user confirmed; the backend re-derives it and aborts on any difference.
struct DeletePlan: Codable, Sendable, Hashable {
    var targets: [DeleteTarget]
    var staleEntries: [StaleEntry]
}

struct MachineDeleteResult: Codable, Sendable, Hashable {
    var name: String
    var success: Bool
    var message: String
}

struct GroupDeleteResult: Codable, Sendable, Hashable {
    var environment: String
    var results: [MachineDeleteResult]
}

struct HostInfo: Codable, Sendable, Hashable {
    var platform: String
    var architecture: String
    var cpu: Double?
    var memoryGib: Double?
}

struct Machine: Codable, Sendable, Hashable, Identifiable {
    var id: String
    var runtimeId: String?
    var name: String
    var runtime: String
    var orchestrator: String?
    var environment: String
    var state: String
    var cpu: Double?
    var memoryGib: Double?
    var diskGib: Double?
    var diskUsedGib: Double?
    var createdAt: Int64?
    var ips: [String]
    var kubernetes: String
    /// Decided by the backend: how "delete" works for this machine, or nil when it cannot be deleted.
    var deleteKind: DeleteKind?
}

struct ProviderStatus: Codable, Sendable, Hashable, Identifiable {
    var id: String
    var label: String
    var status: String
    var message: String?
}

struct InventorySummary: Codable, Sendable, Hashable {
    var running: Int
    var cpu: Double
    var memoryGib: Double
    var diskGib: Double
    var unknownResources: Int
    var warnings: [String]
}

struct Inventory: Codable, Sendable, Hashable {
    var mode: String
    var timestamp: String
    var host: HostInfo
    var machines: [Machine]
    var providers: [ProviderStatus]
    var summary: InventorySummary
}

struct EnvironmentProfileResult: Codable, Sendable, Hashable {
    var profileId: String
    var created: Bool
    var updatedHosts: [String]
}

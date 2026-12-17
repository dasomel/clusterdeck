import Foundation
import Observation

struct PendingEnvDelete: Identifiable, Sendable {
    var environment: String
    var plan: DeletePlan
    var id: String { environment }
}

struct PendingMachineDelete: Identifiable, Sendable {
    var machine: Machine
    var plan: DeletePlan
    var id: String { machine.id }
}

/// View state and actions of the Infrastructure screen (port of InfrastructureScreen.tsx logic).
/// Lifecycle serialization lives in the Rust core; this layer only shows busy state and errors.
@MainActor @Observable
final class InfrastructureModel {
    var filter = ""
    private(set) var collapsedEnvs: Set<String> = []
    /// Per-identical-group manual toggles; absent means "follow the filter-driven default".
    private(set) var groupOverrides: [String: Bool] = [:]
    var deleteEnv: PendingEnvDelete?
    var deleteMachine: PendingMachineDelete?

    let busy = BusyTracker()
    let runtime: LocalRuntimeModel

    @ObservationIgnored private let api: ClusterDeckAPI
    @ObservationIgnored private let inventory: InventoryStore
    @ObservationIgnored private let profiles: ProfilesStore
    @ObservationIgnored private let status: StatusStore

    init(api: ClusterDeckAPI, inventory: InventoryStore, profiles: ProfilesStore, status: StatusStore) {
        self.api = api
        self.inventory = inventory
        self.profiles = profiles
        self.status = status
        runtime = LocalRuntimeModel(api: api, status: status)
        runtime.onChanged = { [inventory] in await inventory.refresh() }
    }

    // MARK: expansion

    func isExpanded(_ environment: String) -> Bool { !collapsedEnvs.contains(environment) }

    func toggleEnv(_ environment: String) {
        if collapsedEnvs.contains(environment) { collapsedEnvs.remove(environment) } else { collapsedEnvs.insert(environment) }
    }

    private func overrideKey(_ env: String, _ group: MachineGroup) -> String { env + "\u{1F}" + group.key }

    func isGroupOpen(environment: String, group: MachineGroup) -> Bool {
        groupOverrides[overrideKey(environment, group)] ?? InfrastructureLogic.autoOpen(group, query: filter)
    }

    func toggleGroup(environment: String, group: MachineGroup) {
        groupOverrides[overrideKey(environment, group)] = !isGroupOpen(environment: environment, group: group)
    }

    // MARK: environment delete (plan -> typed confirm -> execute; ADR-0012 D11)

    func planDeleteGroup(_ environment: String) async {
        await busy.run(environment) {
            do {
                deleteEnv = PendingEnvDelete(environment: environment, plan: try await api.planEnvironmentDelete(environment))
            } catch {
                status.pushStatus(.error, "Cannot delete group \"\(environment)\"", [InfrastructureLogic.errorText(error)])
            }
        }
    }

    func runDeleteGroup(_ pending: PendingEnvDelete) async {
        let environment = pending.environment
        await busy.run(environment) {
            do {
                let results = try await api.deleteEnvironmentGroup(environment, pending.plan).results
                deleteEnv = nil
                let failed = results.filter { !$0.success }
                if failed.isEmpty {
                    status.pushStatus(.success, "Deleted group \"\(environment)\" (\(InfrastructureLogic.machineCount(results.count)))")
                } else {
                    status.pushStatus(.error,
                                      "Group \"\(environment)\": \(failed.count) of \(InfrastructureLogic.machineCount(results.count)) failed to delete",
                                      failed.map { "\($0.name): \($0.message)" })
                }
            } catch {
                deleteEnv = nil
                status.pushStatus(.error, "Failed to delete group \"\(environment)\"", [InfrastructureLogic.errorText(error)])
            }
            await inventory.refresh()
            await runtime.reload()
        }
    }

    // MARK: machine delete

    /// Vagrant machines are identified by project directory + machine name (never a basename);
    /// Colima by profile name. The backend decides everything else.
    func planDeleteMachine(_ m: Machine) async {
        await busy.run(m.id) {
            do {
                let plan = m.orchestrator == "vagrant"
                    ? try await api.planLocalRuntimeDelete(.vagrant, m.name, m.environment)
                    : try await api.planLocalRuntimeDelete(.colima, m.runtimeId ?? "", nil)
                deleteMachine = PendingMachineDelete(machine: m, plan: plan)
            } catch {
                status.pushStatus(.error, "Cannot delete \(m.name)", [InfrastructureLogic.errorText(error)])
            }
        }
    }

    func runDeleteMachine(_ pending: PendingMachineDelete) async {
        let m = pending.machine
        await busy.run(m.id) {
            do {
                let result = try await api.deleteLocalRuntime(pending.plan)
                deleteMachine = nil
                status.pushStatus(result.success ? .success : .error,
                                  "\(m.name): delete \(result.success ? "succeeded" : "failed")",
                                  result.success ? nil : [result.message])
            } catch {
                deleteMachine = nil
                status.pushStatus(.error, "Failed to delete \(m.name)", [InfrastructureLogic.errorText(error)])
            }
            await inventory.refresh()
            await runtime.reload()
        }
    }

    // MARK: create profile from environment

    /// Returns the profile id on success so the caller can navigate (`onClusterReady`).
    func setUpCluster(_ environment: String) async -> String? {
        await busy.run(environment) {
            do {
                let result = try await inventory.createFromEnvironment(environment)
                if result.created {
                    status.pushStatus(.success, "Cluster \(result.profileId) created")
                } else if !result.updatedHosts.isEmpty {
                    status.pushStatus(.success, "Cluster \(result.profileId) updated (\(result.updatedHosts.joined(separator: ", ")) refreshed)")
                } else {
                    status.pushStatus(.success, "Cluster \(result.profileId) already up to date")
                }
                await profiles.reload()
                profiles.select(result.profileId)
                return result.profileId
            } catch {
                status.pushStatus(.error, "Failed to create cluster profile", [InfrastructureLogic.errorText(error)])
                return nil
            }
        }
    }

    // MARK: visibility / demo

    /// Called when the screen becomes visible: re-reads the inventory and the local runtimes.
    func didBecomeVisible() async {
        async let inv: Void = inventory.refresh()
        async let rt: Void = runtime.reload()
        _ = await (inv, rt)
    }

    func setDemo(_ value: Bool) async { await inventory.setDemo(value) }
}

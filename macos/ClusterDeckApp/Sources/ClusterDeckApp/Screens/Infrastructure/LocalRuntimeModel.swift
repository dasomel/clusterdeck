import AppKit
import Foundation
import Observation

enum LifecycleAction: String, Sendable { case start, stop, restart }

struct PendingLifecycle: Sendable {
    var action: LifecycleAction
    var host: DiscoveredLocalHost
}

struct PendingHostDelete: Sendable {
    var host: DiscoveredLocalHost
    var plan: DeletePlan
}

/// State and actions of the Local Runtimes panel (port of LocalRuntimePanel.tsx logic).
@MainActor @Observable
final class LocalRuntimeModel {
    private(set) var hosts: [DiscoveredLocalHost] = []
    private(set) var loading = false
    var lifecycleConfirm: PendingLifecycle?
    var deleteHost: PendingHostDelete?
    let busy = BusyTracker()

    /// Called after this panel deletes an instance, so the inventory re-reads too.
    @ObservationIgnored var onChanged: (@MainActor () async -> Void)?

    @ObservationIgnored private let api: ClusterDeckAPI
    @ObservationIgnored private let status: StatusStore

    init(api: ClusterDeckAPI, status: StatusStore) {
        self.api = api
        self.status = status
    }

    static func instanceKey(_ host: DiscoveredLocalHost) -> String { "\(host.provider)-\(host.instanceName)" }

    func reload() async {
        loading = true
        do { hosts = try await api.detectLocalHosts() } catch { hosts = [] }
        loading = false
    }

    // MARK: delete (Colima/Lima only; Vagrant is deleted from the inventory, ADR-0012 D11)

    func planDelete(_ host: DiscoveredLocalHost) async {
        guard let provider = InfrastructureLogic.lifecycleProvider(host.provider),
              let deleteProvider = LocalRuntimeDeleteProvider(rawValue: provider.rawValue) else { return }
        await busy.run(Self.instanceKey(host)) {
            do {
                deleteHost = PendingHostDelete(host: host, plan: try await api.planLocalRuntimeDelete(deleteProvider, host.instanceName, nil))
            } catch {
                status.pushStatus(.error, "Cannot delete \(host.instanceName)", [InfrastructureLogic.errorText(error)])
            }
        }
    }

    func runDelete(_ pending: PendingHostDelete) async {
        let host = pending.host
        await busy.run(Self.instanceKey(host)) {
            do {
                let result = try await api.deleteLocalRuntime(pending.plan)
                deleteHost = nil
                status.pushStatus(result.success ? .success : .error,
                                  "\(host.instanceName): delete \(result.success ? "succeeded" : "failed")",
                                  result.success ? nil : [result.message])
            } catch {
                deleteHost = nil
                status.pushStatus(.error, "Failed to delete \(host.instanceName)", [InfrastructureLogic.errorText(error)])
            }
            await reload()
            await onChanged?()
        }
    }

    // MARK: lifecycle (serialized per instance by the core's LifecycleGuard; UI shows busy + errors)

    func runLifecycle(_ host: DiscoveredLocalHost, _ action: LifecycleAction) async {
        guard let provider = InfrastructureLogic.lifecycleProvider(host.provider) else { return }
        await busy.run(Self.instanceKey(host)) {
            do {
                let result: LifecycleActionResult
                switch action {
                case .start: result = try await api.startLocalRuntime(provider, host.instanceName)
                case .stop: result = try await api.stopLocalRuntime(provider, host.instanceName)
                case .restart: result = try await api.restartLocalRuntime(provider, host.instanceName)
                }
                status.pushStatus(result.success ? .success : .error,
                                  "\(host.instanceName): \(action.rawValue) \(result.success ? "succeeded" : "failed")",
                                  result.success ? nil : [result.message])
                await reload()
            } catch {
                status.pushStatus(.error, "Failed to \(action.rawValue) \(host.instanceName)", [InfrastructureLogic.errorText(error)])
            }
        }
    }

    func confirmLifecycle() async {
        guard let pending = lifecycleConfirm else { return }
        await runLifecycle(pending.host, pending.action)
        lifecycleConfirm = nil
    }

    func openShell(_ host: DiscoveredLocalHost) async {
        guard let provider = InfrastructureLogic.lifecycleProvider(host.provider) else { return }
        do {
            if let note = try await api.openLocalRuntimeShell(provider, host.instanceName), !note.isEmpty {
                status.pushStatus(.warning, note)
            }
        } catch {
            status.pushStatus(.error, "Failed to open shell for \(host.instanceName)", [InfrastructureLogic.errorText(error)])
        }
    }

    func openContext(_ host: DiscoveredLocalHost) async {
        guard let provider = InfrastructureLogic.lifecycleProvider(host.provider) else { return }
        do {
            if let note = try await api.openLocalRuntimeContext(provider, host.instanceName), !note.isEmpty {
                status.pushStatus(.warning, note)
            }
        } catch {
            status.pushStatus(.error, "Failed to open runtime context for \(host.instanceName)", [InfrastructureLogic.errorText(error)])
        }
    }

    func copyInfo(_ host: DiscoveredLocalHost) {
        NSPasteboard.general.clearContents()
        if NSPasteboard.general.setString(InfrastructureLogic.runtimeInfoText(host), forType: .string) {
            status.pushStatus(.success, "Copied \(host.instanceName) info")
        } else {
            status.pushStatus(.error, "Failed to copy to clipboard")
        }
    }
}

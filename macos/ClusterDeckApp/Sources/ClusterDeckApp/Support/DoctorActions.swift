import Foundation

/// The action ids `diagnose_profile` may emit; each maps to an existing shell call (ADR-0017 D2).
enum DoctorAction: String, Sendable, Hashable, CaseIterable {
    case connect
    case startVm = "start_vm"
    case generateAliases = "generate_aliases"
    case fetchKubeconfig = "fetch_kubeconfig"
    case rescanEndpoints = "rescan_endpoints"
    case syncHosts = "sync_hosts"
    case approveDns = "approve_dns"
    case bootstrap
    case openLocalNetworkSettings = "open_local_network_settings"

    /// Confirmed by the shell even if the report forgets to ask.
    func needsConfirmation(for profile: Profile) -> Bool {
        switch self {
        case .startVm, .syncHosts, .bootstrap: true
        // Connect syncs host names too, which may raise the admin prompt.
        case .connect: profile.hostMapping != .off
        default: false
        }
    }

    static let localNetworkSettingsURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocalNetwork")!

    /// Why this profile cannot run the action from here; nil when it can.
    func blocker(for profile: Profile) -> String? {
        switch self {
        case .startVm:
            guard let runtime = profile.localRuntime else {
                return "This profile is not linked to a local VM. Start the machine yourself, then run Diagnose again."
            }
            return runtime.provider == .vagrant
                ? "ClusterDeck cannot start Vagrant machines. Run `vagrant up` in the project directory, then run Diagnose again."
                : nil
        case .bootstrap:
            return profile.bootstrap.enabled ? nil : "Turn on SSH bootstrap in Edit Cluster, then Connect."
        default:
            return nil
        }
    }
}

struct PendingFix: Sendable, Hashable, Identifiable {
    var action: DoctorAction
    var label: String
    var message: String
    var id: String { action.rawValue }

    static func message(_ action: DoctorAction, profile: Profile) -> String {
        switch action {
        case .startVm: "Start the local VM \"\(profile.localRuntime?.instance ?? "")\" for \(profile.name)?"
        case .syncHosts: "Update this Mac's host name mapping for \(profile.name)? macOS may ask for your administrator password."
        case .connect: "Connect and sync \(profile.name)? macOS may ask for your administrator password."
        case .bootstrap: "Deploy your SSH key to \(profile.name)'s hosts? Enter the bootstrap password next, then press Connect / Sync."
        default: "Run this fix for \(profile.name)?"
        }
    }
}

import Foundation
import Observation

/// Display text for an error thrown by the core API (translated stable codes included).
func kubeconfigErrorText(_ error: Error) -> String {
    (error as? APIError)?.userMessage ?? error.localizedDescription
}

/// Screen data for the Kubeconfig section (port of the state in KubeconfigScreen.tsx).
@MainActor @Observable
final class KubeconfigModel {
    private(set) var userConfig: UserKubeconfigDetails?
    private(set) var backups: [KubeconfigBackupInfo] = []
    private(set) var managedConfigs: [ManagedProfileKubeconfig] = []
    private(set) var profiles: [Profile] = []
    private(set) var loading = true

    init() {}

    /// Re-reads everything. `include_raw` stays off here; the raw view is fetched on demand.
    func reload(api: ClusterDeckAPI, status: StatusStore) async {
        loading = true
        defer { loading = false }
        do {
            async let config = api.getUserKubeconfigDetails(false)
            async let baks = api.listKubeconfigBackups()
            async let managed = api.listManagedProfileKubeconfigs()
            async let profs = api.listProfiles()
            let (c, b, m, p) = try await (config, baks, managed, profs)
            userConfig = c; backups = b; managedConfigs = m; profiles = p
        } catch {
            status.pushStatus(.error, "Failed to load kubeconfig details", [kubeconfigErrorText(error)])
        }
    }

    var metaText: String {
        if let c = userConfig, c.exists {
            return "~/.kube/config (\(c.contexts.count) contexts, current: \(c.currentContext ?? Format.dash))"
        }
        return "~/.kube/config (does not exist)"
    }
}

/// User-triggered mutations shared by the tabs. Each returns whether it succeeded; the banner is
/// pushed here so the views stay presentational. Messages from the core (which mention the safety
/// backup it took) are surfaced verbatim as banner details.
@MainActor
enum KubeconfigActions {
    static func switchContext(_ name: String, api: ClusterDeckAPI, status: StatusStore) async -> Bool {
        do {
            try await api.setCurrentContext(name)
            status.pushStatus(.success, "Switched to context: \(name)")
            return true
        } catch {
            status.pushStatus(.error, "Failed to switch context", [kubeconfigErrorText(error)])
            return false
        }
    }

    static func deleteContext(_ name: String, api: ClusterDeckAPI, status: StatusStore) async -> Bool {
        do {
            try await api.deleteUserKubeContext(name)
            status.pushStatus(.success, "Deleted context: \(name)")
            return true
        } catch {
            status.pushStatus(.error, "Failed to delete context", [kubeconfigErrorText(error)])
            return false
        }
    }

    static func moveCurrentConfig(api: ClusterDeckAPI, status: StatusStore) async -> Bool {
        do {
            let res = try await api.backupKubeconfig(true)
            if res.backedUp {
                status.pushStatus(.success, "Kubeconfig moved to ~/.kube/bak", [res.message])
            } else {
                status.pushStatus(.warning, "No ~/.kube/config to backup", [res.message])
            }
            return true
        } catch {
            status.pushStatus(.error, "Backup failed", [kubeconfigErrorText(error)])
            return false
        }
    }

    static func restore(_ filename: String, api: ClusterDeckAPI, status: StatusStore) async -> Bool {
        do {
            let res = try await api.restoreKubeconfigBackup(filename)
            status.pushStatus(.success, "Restored kubeconfig", [res.message])
            return true
        } catch {
            status.pushStatus(.error, "Restore failed", [kubeconfigErrorText(error)])
            return false
        }
    }

    static func deleteBackup(_ filename: String, api: ClusterDeckAPI, status: StatusStore) async -> Bool {
        do {
            try await api.deleteKubeconfigBackup(filename)
            status.pushStatus(.success, "Deleted backup: \(filename)")
            return true
        } catch {
            status.pushStatus(.error, "Failed to delete backup", [kubeconfigErrorText(error)])
            return false
        }
    }

    static func removeCa(_ ca: TrustedCaEntry, api: ClusterDeckAPI, status: StatusStore) async -> Bool {
        do {
            try await api.removeCa(ca.profileId, ca.secretRef)
            status.pushStatus(.success, "CA Trust Removed", ["\(ca.displayName) removed from profile \"\(ca.profileName)\"."])
            return true
        } catch {
            status.pushStatus(.error, "CA Remove failed", [kubeconfigErrorText(error)])
            return false
        }
    }

    static func openInFinder(_ path: String, api: ClusterDeckAPI, status: StatusStore) async {
        do { try await api.openPathInFinder(path) } catch {
            status.pushStatus(.error, "Failed to open in Finder", [kubeconfigErrorText(error)])
        }
    }

    /// Raw kubeconfig text for the raw view; nil on failure (banner pushed). Never logged.
    static func loadRaw(api: ClusterDeckAPI, status: StatusStore) async -> String? {
        do { return try await api.getUserKubeconfigDetails(true).rawYaml }
        catch {
            status.pushStatus(.error, "Failed to load kubeconfig details", [kubeconfigErrorText(error)])
            return nil
        }
    }
}

/// One trusted CA flattened with its owning profile (TrustedCasTab.tsx `TrustedCaEntry`).
struct TrustedCaEntry: Hashable, Identifiable, Sendable {
    var profileId: String
    var profileName: String
    var secretRef: String
    var subjectCn: String
    var notAfter: String
    var trustedAt: String
    var id: String { "\(profileId)-\(secretRef)" }
    var displayName: String { subjectCn.isEmpty ? secretRef : subjectCn }

    static func all(in profiles: [Profile]) -> [TrustedCaEntry] {
        profiles.flatMap { p in
            p.trustedCas.map {
                TrustedCaEntry(profileId: p.id, profileName: p.name, secretRef: $0.secretRef, subjectCn: $0.subjectCn,
                               notAfter: $0.notAfter, trustedAt: $0.trustedAt)
            }
        }
    }
}

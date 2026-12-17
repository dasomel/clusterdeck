import Foundation

/// Ports of src/lib/messages.ts (banner copy) and the stable-code translation of
/// `formatLoginError` (src/screens/clusters/EndpointLoginControls.tsx).
struct StatusMessageContent: Sendable, Hashable {
    var type: StatusMessage.Kind
    var title: String
    var details: [String]?
}

enum Messages {
    private static func hostTarget(_ h: HostStageResult, _ profile: Profile) -> String {
        if let cfg = profile.hosts.first(where: { $0.name == h.host }) { return "\(h.host) (\(cfg.address):\(cfg.port))" }
        return h.host
    }

    private static func detailText(_ h: HostStageResult) -> String {
        let t = h.detail.trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? "SSH connection failed" : t
    }

    static func connect(_ result: ConnectionResult, _ selected: Profile) -> StatusMessageContent {
        let failed = result.hosts.filter { !$0.reachable }
        let hasErrors = !result.errors.isEmpty
        let k8sVerified = result.verification.kubernetes

        var details: [String] = failed.map { "Host \(hostTarget($0, selected)): \(detailText($0))" }
        details.append(contentsOf: result.errors)

        if failed.isEmpty && !hasErrors && (k8sVerified || selected.kubeconfig == nil) {
            var ok = ["SSH: \(result.hosts.count) host(s) reachable and config written"]
            if let kc = selected.kubeconfig {
                ok.append("Kubernetes: verified (\(result.verification.kubernetesVersion ?? "unknown") at \(result.verification.apiEndpoint ?? kc.context))")
            }
            if !result.endpoints.isEmpty {
                ok.append("Endpoints: discovered \(result.endpoints.count) external service(s) (APISIX/Ingress/Gateways)")
                if selected.hostMapping == .hosts { ok.append("Hosts file: synced cluster endpoints and hosts to /etc/hosts") }
            }
            return .init(type: .success, title: "Connect & Sync completed successfully", details: ok)
        }

        if k8sVerified {
            details.append("Kubernetes: API verified (\(result.verification.kubernetesVersion ?? "") at \(result.verification.apiEndpoint ?? ""))")
        }
        if !result.endpoints.isEmpty {
            details.append("Endpoints: discovered \(result.endpoints.count) external service(s) (APISIX/Ingress/Gateways)")
        }
        let allFailed = failed.count == result.hosts.count && !k8sVerified
        return .init(type: .warning, title: allFailed ? "Connect & Sync failed" : "Connect & Sync completed with warnings",
                     details: details.isEmpty ? nil : details)
    }

    static func test(_ hosts: [HostStageResult], _ selected: Profile) -> StatusMessageContent {
        let failed = hosts.filter { !$0.reachable }
        if failed.isEmpty {
            return .init(type: .success, title: "Test Connection succeeded", details: ["All \(hosts.count) host(s) reachable via SSH"])
        }
        let details = failed.map { "\(hostTarget($0, selected)): \(detailText($0))" }
        return .init(type: .warning, title: "Test Connection: \(failed.count) of \(hosts.count) host(s) unreachable", details: details)
    }

    static func deleteProfileConfirm(_ profile: Profile) -> (title: String, message: String, confirmLabel: String) {
        ("Delete Profile \"\(profile.name)\"?",
         "Are you sure you want to delete profile \"\(profile.name)\" (\(profile.id))? This will permanently remove its configuration, SSH alias, and locally synced kubeconfig.",
         "Delete Profile")
    }
}

enum LoginMessages {
    /// Text for a service-login error code reported by the core.
    static func loginError(code: String, secretRef: String, serviceName: String) -> String {
        switch LoginErrorCode(rawValue: code.trimmingCharacters(in: .whitespacesAndNewlines)) {
        case .forbidden: return "Your credentials for this cluster cannot read \(secretRef)"
        case .notFound: return "Secret \(secretRef) (or its credential key) was not found in the cluster"
        case .impersonationRefused: return "Service login reveal is refused when kubeconfig uses impersonation (as / as-groups / as-user-extra)"
        case .backendMismatch: return "The service behind this endpoint changed; scan endpoints again"
        case .unsupportedService: return "Service \(serviceName) does not have a supported login secret mapping"
        case .timeout: return "Timed out after 10s waiting for kubectl while reading \(secretRef)"
        case .forbiddenCaller: return "This action is only available from the main ClusterDeck window"
        case .kubectlFailed, .none: return "kubectl failed while reading \(secretRef)"
        }
    }

    /// Generic translation of a bare stable code used as a whole error message; nil when not a code.
    static func translateCode(_ message: String) -> String? {
        switch message.trimmingCharacters(in: .whitespacesAndNewlines) {
        case "forbidden_caller": return "This action is only available from the main ClusterDeck window."
        case "forbidden": return "Your credentials for this cluster do not allow this."
        case "not_found": return "The requested item was not found in the cluster."
        case "backend_mismatch": return "The service behind this endpoint changed; scan endpoints again."
        case "unsupported_service": return "This service does not have a supported login secret mapping."
        case "impersonation_refused": return "Refused because kubeconfig uses impersonation (as / as-groups / as-user-extra)."
        case "timeout": return "Timed out waiting for kubectl."
        case "kubectl_failed": return "kubectl failed."
        default: return nil
        }
    }
}

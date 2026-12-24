import Foundation

struct HostStageResult: Codable, Sendable, Hashable {
    var host: String
    var reachable: Bool
    var detail: String
}

struct BootstrapResult: Codable, Sendable, Hashable {
    var host: String
    var keyDeployed: Bool
    var verified: Bool
    var detail: String
}

struct KubeconfigSummary: Codable, Sendable, Hashable {
    var clusterName: String
    var contextName: String
    var localPath: String
}

struct VerificationResult: Codable, Sendable, Hashable {
    var ssh: Bool
    var kubeconfig: Bool
    var kubernetes: Bool
    var nodeCount: Int?
    var kubernetesVersion: String?
    var apiEndpoint: String?
    var lastVerified: String?
    /// What Connect healed after the VM was recreated; absent when nothing was.
    var recreated: RecreateNotice?
}

struct RecreateNotice: Codable, Sendable, Hashable {
    var detectedAt: String
    var healed: [String]
}

struct DiscoveredEndpoint: Codable, Sendable, Hashable {
    var id: String?
    var host: String
    var ip: String
    var source: String
    var resourceName: String
    var backendService: String?
    var backendUpstream: String?
    var ssoOidc: Bool?
}

enum LoginErrorCode: String, Codable, Sendable, Hashable {
    case forbiddenCaller = "forbidden_caller"
    case forbidden
    case notFound = "not_found"
    case backendMismatch = "backend_mismatch"
    case unsupportedService = "unsupported_service"
    case impersonationRefused = "impersonation_refused"
    case timeout
    case kubectlFailed = "kubectl_failed"
}

struct SsoHint: Codable, Sendable, Hashable {
    /// Realm from the backend pod's issuer env; nil when only the APISIX openid-connect plugin is known.
    var realm: String?
}

struct EndpointLoginOption: Codable, Sendable, Hashable {
    var endpointId: String
    var routeNamespace: String
    var routeResource: String
    var host: String
    var namespace: String
    var serviceName: String
    var secretName: String
    var sso: SsoHint?
}

/// Holds a revealed password: never log or persist (ADR-0014). Not `CustomStringConvertible` on purpose;
/// `description` redacts so accidental string interpolation does not leak it.
struct LoginAccount: Codable, Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    var label: String
    /// Secret data key of a realm user; shown when the template made the username differ.
    var key: String?
    var username: String?
    var password: String
    var description: String { "LoginAccount(label: \(label), password: <redacted>)" }
    var debugDescription: String { description }
}

/// One source of accounts; a failing source has `error` set and no accounts.
struct LoginGroup: Codable, Sendable, Hashable {
    var label: String
    var namespace: String
    var secretName: String
    var accounts: [LoginAccount]
    var error: LoginErrorCode?
}

struct RevealedEndpointLogin: Codable, Sendable, Hashable {
    var endpointId: String
    var routeNamespace: String
    var routeResource: String
    var host: String
    var namespace: String
    var serviceName: String
    var groups: [LoginGroup]
}

struct ScanEndpointsResult: Codable, Sendable, Hashable {
    var endpoints: [DiscoveredEndpoint]
    var warning: String?
}

enum CaTrustStatus: String, Codable, Sendable, Hashable { case new, trusted, rotated }

struct DiscoveredCaView: Codable, Sendable, Hashable, Identifiable {
    var secretRef: String
    var sourceHosts: [String]
    var subjectCn: String
    var notAfter: String
    var fingerprintSha256: String
    var status: CaTrustStatus
    var warnings: [String]
    var id: String { secretRef }
}

struct TrustedCa: Codable, Sendable, Hashable, Identifiable {
    var secretRef: String
    var fingerprintSha256: String
    var fingerprintSha1: String
    var subjectCn: String
    var notAfter: String
    var trustedAt: String
    var id: String { secretRef }
}

struct ConnectionResult: Codable, Sendable, Hashable {
    var hosts: [HostStageResult]
    var aliasesWritten: Bool
    var kubeconfig: KubeconfigSummary?
    var verification: VerificationResult
    var endpoints: [DiscoveredEndpoint]
    var errors: [String]
}

/// Frontend session view of a ConnectionResult. `verification` is nil when no step in this session
/// measured it (e.g. a probe-only Test connection), so the rail falls back to the persisted status.
struct SessionResult: Sendable, Hashable {
    var hosts: [HostStageResult]
    var aliasesWritten: Bool
    var kubeconfig: KubeconfigSummary?
    var verification: VerificationResult?
    var endpoints: [DiscoveredEndpoint]
    var errors: [String]

    init(hosts: [HostStageResult] = [], aliasesWritten: Bool = false, kubeconfig: KubeconfigSummary? = nil,
         verification: VerificationResult? = nil, endpoints: [DiscoveredEndpoint] = [], errors: [String] = []) {
        self.hosts = hosts; self.aliasesWritten = aliasesWritten; self.kubeconfig = kubeconfig
        self.verification = verification; self.endpoints = endpoints; self.errors = errors
    }

    init(_ r: ConnectionResult) {
        self.init(hosts: r.hosts, aliasesWritten: r.aliasesWritten, kubeconfig: r.kubeconfig,
                  verification: r.verification, endpoints: r.endpoints, errors: r.errors)
    }
}

struct DiscoveredHost: Codable, Sendable, Hashable {
    var address: String
    var sshOpen: Bool
}

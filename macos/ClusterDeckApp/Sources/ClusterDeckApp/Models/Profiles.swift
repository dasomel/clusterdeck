import Foundation

// Ports of src/api/types.ts. Same type names, camelCase properties; wire format is snake_case
// (see ClusterDeckJSON).

enum AuthMode: String, Codable, Sendable, Hashable { case key, password }

struct Host: Codable, Sendable, Hashable {
    var name: String
    var address: String
    var port: Int
    var user: String
    var identityFile: String?
    var auth: AuthMode

    init(name: String, address: String, port: Int = 22, user: String, identityFile: String? = nil, auth: AuthMode = .key) {
        self.name = name; self.address = address; self.port = port; self.user = user
        self.identityFile = identityFile; self.auth = auth
    }
}

struct Bastion: Codable, Sendable, Hashable {
    var name: String
    var address: String
    var port: Int
    var user: String
    var identityFile: String?

    init(name: String, address: String, port: Int = 22, user: String, identityFile: String? = nil) {
        self.name = name; self.address = address; self.port = port; self.user = user; self.identityFile = identityFile
    }
}

struct BootstrapPolicy: Codable, Sendable, Hashable {
    var enabled: Bool
    var retries: Int
    var retryDelaySecs: Int

    init(enabled: Bool = false, retries: Int = 3, retryDelaySecs: Int = 2) {
        self.enabled = enabled; self.retries = retries; self.retryDelaySecs = retryDelaySecs
    }
}

struct KubeconfigSource: Codable, Sendable, Hashable {
    var remotePath: String
    var controlPlane: String
    var localPath: String
    var context: String
}

enum LocalRuntimeProvider: String, Codable, Sendable, Hashable {
    case colima, lima, vagrant

    /// Where the address is re-detected from, as it reads in a sentence.
    var detectionSource: String {
        switch self {
        case .colima: "Colima"
        case .lima: "Lima"
        case .vagrant: "the Vagrant project"
        }
    }
}

struct LocalRuntimeSource: Codable, Sendable, Hashable {
    var provider: LocalRuntimeProvider
    var instance: String
}

enum HostMapping: String, Codable, Sendable, Hashable {
    case off
    case localDns = "local_dns"
    case hosts
}

struct Profile: Codable, Sendable, Hashable, Identifiable {
    var id: String
    var name: String
    var hosts: [Host]
    var bastion: Bastion?
    var bootstrap: BootstrapPolicy
    var kubeconfig: KubeconfigSource?
    var hostMapping: HostMapping
    /// Optional on the wire (skipped when empty); always non-nil here.
    var approvedDnsZones: [String]
    var gatewayAddress: String?
    var ssoUsernameTemplate: String?
    var trustedCas: [TrustedCa]
    var localRuntime: LocalRuntimeSource?

    init(
        id: String, name: String, hosts: [Host] = [], bastion: Bastion? = nil,
        bootstrap: BootstrapPolicy = BootstrapPolicy(), kubeconfig: KubeconfigSource? = nil,
        hostMapping: HostMapping = .off, approvedDnsZones: [String] = [], gatewayAddress: String? = nil,
        ssoUsernameTemplate: String? = nil, trustedCas: [TrustedCa] = [], localRuntime: LocalRuntimeSource? = nil
    ) {
        self.id = id; self.name = name; self.hosts = hosts; self.bastion = bastion; self.bootstrap = bootstrap
        self.kubeconfig = kubeconfig; self.hostMapping = hostMapping; self.approvedDnsZones = approvedDnsZones
        self.gatewayAddress = gatewayAddress; self.ssoUsernameTemplate = ssoUsernameTemplate
        self.trustedCas = trustedCas; self.localRuntime = localRuntime
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, hosts, bastion, bootstrap, kubeconfig, hostMapping, approvedDnsZones
        case gatewayAddress, ssoUsernameTemplate, trustedCas, localRuntime
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        hosts = try c.decode([Host].self, forKey: .hosts)
        bastion = try c.decodeIfPresent(Bastion.self, forKey: .bastion)
        bootstrap = try c.decode(BootstrapPolicy.self, forKey: .bootstrap)
        kubeconfig = try c.decodeIfPresent(KubeconfigSource.self, forKey: .kubeconfig)
        hostMapping = try c.decodeIfPresent(HostMapping.self, forKey: .hostMapping) ?? .off
        approvedDnsZones = try c.decodeIfPresent([String].self, forKey: .approvedDnsZones) ?? []
        gatewayAddress = try c.decodeIfPresent(String.self, forKey: .gatewayAddress)
        ssoUsernameTemplate = try c.decodeIfPresent(String.self, forKey: .ssoUsernameTemplate)
        trustedCas = try c.decodeIfPresent([TrustedCa].self, forKey: .trustedCas) ?? []
        localRuntime = try c.decodeIfPresent(LocalRuntimeSource.self, forKey: .localRuntime)
    }
}

struct InvalidProfileView: Codable, Sendable, Hashable, Identifiable {
    var key: String
    var reason: String
    var fingerprint: String
    var id: String { key }
}

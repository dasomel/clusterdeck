import Foundation

struct LocalKubeContext: Codable, Sendable, Hashable {
    var contextName: String
    var clusterName: String
    var userName: String
    var server: String
}

struct DiscoveredLocalHost: Codable, Sendable, Hashable {
    var provider: String
    var instanceName: String
    var status: String
    var hostName: String
    var address: String
    var port: Int
    var user: String
    var identityFile: String?
    var runtime: String?
    var kubeContext: String?
    var kubeRemotePath: String?
    var arch: String?
    var cpus: Int?
    var memoryBytes: Int64?
    var diskBytes: Int64?
    var dockerContext: String?
    var volatileForward: Bool?
    var vagrantProjectDir: String?
}

struct BackupKubeconfigResult: Codable, Sendable, Hashable {
    var backedUp: Bool
    var backupPath: String?
    var message: String
}

struct MergeKubeconfigResult: Codable, Sendable, Hashable {
    var success: Bool
    var targetPath: String
    var contextName: String
    var clustersCount: Int
    var contextsCount: Int
    var backup: BackupKubeconfigResult?
    var message: String
}

struct KubeconfigBackupInfo: Codable, Sendable, Hashable, Identifiable {
    var filename: String
    var path: String
    var sizeBytes: Int64
    var modifiedAt: String
    var id: String { filename }
}

struct KubeContextInfo: Codable, Sendable, Hashable, Identifiable {
    var name: String
    var cluster: String
    var user: String
    var server: String
    var isCurrent: Bool
    var id: String { name }
}

struct UserKubeconfigDetails: Codable, Sendable, Hashable {
    var path: String
    var exists: Bool
    var sizeBytes: Int64
    var currentContext: String?
    var contexts: [KubeContextInfo]
    var rawYaml: String?
}

struct ManagedProfileKubeconfig: Codable, Sendable, Hashable, Identifiable {
    var profileId: String
    var profileName: String
    var path: String
    var exists: Bool
    var sizeBytes: Int64
    var currentContext: String?
    var server: String?
    var id: String { profileId }
}

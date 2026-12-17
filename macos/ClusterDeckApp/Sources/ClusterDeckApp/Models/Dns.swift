import Foundation

struct HostnameConflict: Codable, Sendable, Hashable {
    var hostname: String
    var ourIp: String
    var otherIp: String
    /// Profile id owning the other entry; nil for an unmanaged /etc/hosts line.
    var otherOwner: String?
    /// True when our entry appears first in /etc/hosts (the resolver uses the first match).
    var weWin: Bool
}

enum DnsConflictKind: String, Codable, Sendable, Hashable {
    case unowned
    case ownedByOtherProfile = "owned_by_other_profile"
    case invalidZone = "invalid_zone"
    case unreadable
    case claimedByMultiple = "claimed_by_multiple"
}

/// ADR-0011: a zone local DNS could not publish. `profileIds` are the claimants (on-disk owner last).
struct DnsConflict: Codable, Sendable, Hashable {
    var zone: String
    var kind: DnsConflictKind
    var profileIds: [String]
}

enum SkippedReasonKind: String, Codable, Sendable, Hashable {
    case outsideZones = "outside_zones"
    case coveredByOtherProfile = "covered_by_other_profile"
    case invalidDnsName = "invalid_dns_name"
    case invalidIpv4 = "invalid_ipv4"
}

/// A discovered host local DNS did not publish; `suggestedZones` are approvable parents.
struct DnsSkippedHost: Codable, Sendable, Hashable {
    var profileId: String
    var host: String
    var reason: String
    var reasonKind: SkippedReasonKind
    var suggestedZones: [String]
}

struct SyncHostsResult: Codable, Sendable, Hashable {
    var success: Bool
    var endpointsCount: Int
    var hostsCount: Int
    var endpoints: [DiscoveredEndpoint]
    var message: String
    var warning: String?
    var conflicts: [HostnameConflict]
    /// Absent from older backends; only set for local-DNS profiles.
    var dnsConflicts: [DnsConflict]?
    var skippedHosts: [DnsSkippedHost]?
    var dnsPrompted: Bool?
}

struct DnsApplyView: Codable, Sendable, Hashable {
    var conflicts: [DnsConflict]
    var skippedHosts: [DnsSkippedHost]
    var prompted: Bool
    var cancelled: Bool
    /// Zone name -> record count. Keys are user data and are never case-converted.
    var zoneRecords: [String: Int]?
}

struct HostsFileStatus: Codable, Sendable, Hashable {
    var managedByProfile: Bool
    var isSynced: Bool
    var activeEntries: [String]
    var pendingEntries: [String]
    var conflicts: [HostnameConflict]
}

struct LocalDnsZoneView: Codable, Sendable, Hashable {
    var zone: String
    var owner: String
    var records: Int
}

struct LocalDnsStatus: Codable, Sendable, Hashable {
    var agentLoaded: Bool
    var pid: Int?
    var generation: Int
    var loadedGeneration: Int?
    var lastError: String?
    var port: Int
    var zones: [LocalDnsZoneView]
}

struct SuggestedDnsZones: Codable, Sendable, Hashable {
    var zones: [String]
    /// Host name -> suggested zones. Keys are hostnames and are never case-converted.
    var byHost: [String: [String]]
}

struct LocalDnsDisableResult: Codable, Sendable, Hashable {
    var removed: [String]
    var cancelled: Bool
    var agentRemoved: Bool
}

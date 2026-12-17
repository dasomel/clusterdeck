import Foundation

/// Tone of a DNS status label; the view maps it onto Theme colors.
enum EndpointsTone: Sendable, Hashable { case success, warning, tertiary }

struct EndpointsStatusLabel: Sendable, Hashable {
    var label: String
    var tone: EndpointsTone
}

/// Pure presentation logic of EndpointsTab.tsx (zone status, approved-zone matching, banners), kept
/// free of SwiftUI so it can be unit-tested.
struct EndpointsDnsPresentation: Sendable {
    var profile: Profile
    var dnsStatus: LocalDnsStatus?
    var dnsConflicts: [DnsConflict]
    var dnsSkipped: [DnsSkippedHost]

    struct ZoneRow: Sendable, Hashable { var zone: String; var state: String; var records: Int }

    var isLocalDns: Bool { profile.hostMapping == .localDns }

    var modeLabel: String {
        switch profile.hostMapping {
        case .localDns: "Local DNS"
        case .hosts: "Hosts (/etc/hosts)"
        case .off: "Off"
        }
    }

    var aliasZone: String {
        "\(profile.id.lowercased().replacingOccurrences(of: "_", with: "-")).\(nodeAliasDomain)"
    }

    var isResponderRunning: Bool { dnsStatus?.agentLoaded == true && dnsStatus?.pid != nil }

    func isZoneServedByUs(_ zone: String) -> Bool {
        let lower = zone.lowercased()
        return dnsStatus?.zones.contains { $0.zone.lowercased() == lower && $0.owner == profile.id } ?? false
    }

    func zoneStatus(_ zone: String) -> EndpointsStatusLabel {
        let lower = zone.lowercased()
        if let conflict = dnsConflicts.first(where: { $0.zone.lowercased() == lower }) {
            return .init(label: "Conflict: \(conflict.zone)", tone: .warning)
        }
        if let served = dnsStatus?.zones.first(where: { $0.zone.lowercased() == lower }), served.owner != profile.id {
            return .init(label: "Served by another profile (\(served.owner))", tone: .tertiary)
        }
        if isResponderRunning && isZoneServedByUs(zone) {
            return .init(label: "Served by local DNS (\(zone))", tone: .success)
        }
        if !isResponderRunning { return .init(label: "Local DNS responder not running", tone: .tertiary) }
        return .init(label: "Pending: press Sync to local DNS", tone: .tertiary)
    }

    /// Longest approved zone that covers `host`, if any.
    func approvedZone(for host: String) -> String? {
        let lowerHost = host.lowercased()
        return profile.approvedDnsZones
            .filter { zone in
                let z = zone.lowercased()
                return lowerHost == z || lowerHost.hasSuffix(".\(z)")
            }
            .sorted { $0.count > $1.count }
            .first
    }

    var zoneRows: [ZoneRow] {
        ([aliasZone] + profile.approvedDnsZones).map { zone in
            let lower = zone.lowercased()
            let served = dnsStatus?.zones.first { $0.zone.lowercased() == lower }
            let conflict = dnsConflicts.first { $0.zone.lowercased() == lower }
            let state: String
            if let conflict {
                state = "conflict (\(conflict.kind.rawValue))"
            } else if dnsStatus == nil {
                state = "unknown"
            } else if let served {
                state = served.owner == profile.id ? (isResponderRunning ? "served" : "responder not running") : "owned by \(served.owner)"
            } else {
                state = "not served"
            }
            return ZoneRow(zone: zone, state: state, records: served?.records ?? 0)
        }
    }

    /// Per-endpoint DNS status line (local DNS profiles only).
    func endpointStatus(host: String) -> EndpointsStatusLabel {
        let lowerHost = host.lowercased()
        if let conflict = dnsConflicts.first(where: {
            let z = $0.zone.lowercased()
            return lowerHost == z || lowerHost.hasSuffix(".\(z)")
        }) {
            return .init(label: "Conflict: \(conflict.zone)", tone: .warning)
        }
        let skipped = dnsSkipped.first { $0.host.lowercased() == lowerHost }
        switch skipped?.reasonKind {
        case .coveredByOtherProfile:
            let covering = dnsStatus?.zones.first {
                let z = $0.zone.lowercased()
                return lowerHost == z || lowerHost.hasSuffix(".\(z)")
            }
            return .init(label: covering.map { "Served by another profile (\($0.owner))" } ?? "Served by another profile", tone: .tertiary)
        case .invalidDnsName:
            return .init(label: "Not served (invalid DNS name)", tone: .warning)
        case .invalidIpv4:
            return .init(label: "Not served (invalid IPv4 address)", tone: .warning)
        default:
            break
        }
        guard let matched = approvedZone(for: host) else {
            return .init(label: "Not served (outside approved zones)", tone: .tertiary)
        }
        return zoneStatus(matched)
    }

    /// Hosts that no approved zone covers; their sorted-by-appearance lowercase names key the
    /// suggestion lookup (`notServedKey` in the React tab).
    func notServedHosts(_ endpoints: [DiscoveredEndpoint]) -> [String] {
        guard isLocalDns else { return [] }
        return endpoints.filter { approvedZone(for: $0.host) == nil }.map { $0.host.lowercased() }
    }

    private func isApproved(_ zone: String) -> Bool {
        profile.approvedDnsZones.contains { $0.lowercased() == zone.lowercased() }
    }

    func availableSuggestedZones(_ suggested: SuggestedDnsZones?) -> [String] {
        guard let suggested else { return [] }
        return suggested.zones.filter { !isApproved($0) }
    }

    /// Per-endpoint "Approve <zone>" buttons.
    func approvableZones(forHost host: String, suggested: SuggestedDnsZones?) -> [String] {
        guard isLocalDns, approvedZone(for: host) == nil else { return [] }
        let lower = host.lowercased()
        if dnsSkipped.contains(where: { $0.host.lowercased() == lower && $0.reasonKind == .coveredByOtherProfile }) { return [] }
        let zones = suggested?.byHost[host] ?? suggested?.byHost[lower] ?? []
        return zones.filter { !isApproved($0) }
    }

    /// Title of the "hosts skipped by local DNS" banner.
    var skippedBannerTitle: String {
        let outside = dnsSkipped.filter { $0.reasonKind == .outsideZones }.count
        var seen = Set<String>()
        let zones = dnsSkipped.flatMap(\.suggestedZones).filter { seen.insert($0).inserted && !isApproved($0) }
        if outside > 0 && !zones.isEmpty {
            return "\(outside) endpoint\(outside == 1 ? " is" : "s are") not served: approve \(zones.joined(separator: ", ")) to publish \(outside == 1 ? "it" : "them")"
        }
        return "Hosts skipped by local DNS. Approve a zone to publish them."
    }

    static func conflictText(_ c: DnsConflict) -> String {
        switch c.kind {
        case .unowned: "a /etc/resolver file for this zone already exists and is not managed by ClusterDeck."
        case .ownedByOtherProfile: "owned by profile \(c.profileIds.last ?? "unknown"); switch the zone owner to use it here."
        case .claimedByMultiple: "claimed by \(c.profileIds.joined(separator: ", ")); only one profile may own a zone."
        case .unreadable: "the /etc/resolver entry could not be read."
        case .invalidZone: "not a valid private zone."
        }
    }
}

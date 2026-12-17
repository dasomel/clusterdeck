import XCTest
import SwiftUI
@testable import ClusterDeckApp

@MainActor
final class EndpointsDnsPresentationTests: XCTestCase {
    private func status(running: Bool = true, zones: [LocalDnsZoneView] = []) -> LocalDnsStatus {
        LocalDnsStatus(agentLoaded: running, pid: running ? 42 : nil, generation: 3, loadedGeneration: 3, lastError: nil, port: 5353, zones: zones)
    }

    private func pres(_ profile: Profile, _ s: LocalDnsStatus? = nil, conflicts: [DnsConflict] = [], skipped: [DnsSkippedHost] = []) -> EndpointsDnsPresentation {
        .init(profile: profile, dnsStatus: s, dnsConflicts: conflicts, dnsSkipped: skipped)
    }

    private func skip(_ host: String, _ kind: SkippedReasonKind, zones: [String] = []) -> DnsSkippedHost {
        DnsSkippedHost(profileId: "lab", host: host, reason: "r", reasonKind: kind, suggestedZones: zones)
    }

    func testAliasZoneAndModeLabel() {
        let p = pres(EndpointsFixtures.profile("My_Lab", mapping: .localDns))
        XCTAssertEqual(p.aliasZone, "my-lab.clusterdeck.internal")
        XCTAssertEqual(p.modeLabel, "Local DNS")
        XCTAssertEqual(pres(EndpointsFixtures.profile(mapping: .hosts)).modeLabel, "Hosts (/etc/hosts)")
        XCTAssertEqual(pres(EndpointsFixtures.profile(mapping: .off)).modeLabel, "Off")
    }

    func testApprovedZoneMatchesLongestSuffix() {
        let p = pres(EndpointsFixtures.profile(mapping: .localDns, zones: ["example.invalid", "Apps.Example.invalid"]))
        XCTAssertEqual(p.approvedZone(for: "web.apps.example.invalid"), "Apps.Example.invalid")
        XCTAssertEqual(p.approvedZone(for: "example.invalid"), "example.invalid")
        XCTAssertNil(p.approvedZone(for: "badexample.invalid"))
    }

    func testZoneStatusPrecedence() {
        let zone = "example.invalid"
        let profile = EndpointsFixtures.profile(mapping: .localDns, zones: [zone])
        XCTAssertEqual(pres(profile, nil).zoneStatus(zone).label, "Local DNS responder not running")
        XCTAssertEqual(pres(profile, status()).zoneStatus(zone).label, "Pending: press Sync to local DNS")
        let ours = status(zones: [LocalDnsZoneView(zone: "Example.invalid", owner: "lab", records: 2)])
        XCTAssertEqual(pres(profile, ours).zoneStatus(zone), .init(label: "Served by local DNS (example.invalid)", tone: .success))
        let theirs = status(zones: [LocalDnsZoneView(zone: zone, owner: "other", records: 2)])
        XCTAssertEqual(pres(profile, theirs).zoneStatus(zone), .init(label: "Served by another profile (other)", tone: .tertiary))
        let conflict = DnsConflict(zone: zone, kind: .unowned, profileIds: [])
        XCTAssertEqual(pres(profile, ours, conflicts: [conflict]).zoneStatus(zone), .init(label: "Conflict: example.invalid", tone: .warning))
        XCTAssertEqual(pres(profile, status(running: false, zones: ours.zones)).zoneStatus(zone).label, "Local DNS responder not running")
    }

    func testZoneRows() {
        let profile = EndpointsFixtures.profile(mapping: .localDns, zones: ["a.invalid", "b.invalid", "c.invalid"])
        let s = status(zones: [LocalDnsZoneView(zone: "a.invalid", owner: "lab", records: 4), LocalDnsZoneView(zone: "b.invalid", owner: "other", records: 1)])
        let conflict = DnsConflict(zone: "c.invalid", kind: .claimedByMultiple, profileIds: ["x", "y"])
        let rows = pres(profile, s, conflicts: [conflict]).zoneRows
        XCTAssertEqual(rows.map(\.state), ["not served", "served", "owned by other", "conflict (claimed_by_multiple)"])
        XCTAssertEqual(rows[1].records, 4)
        XCTAssertEqual(pres(profile, nil).zoneRows.map(\.state).first, "unknown")
    }

    func testEndpointStatusForSkippedReasons() {
        let profile = EndpointsFixtures.profile(mapping: .localDns, zones: ["example.invalid"])
        let s = status(zones: [LocalDnsZoneView(zone: "other.invalid", owner: "other", records: 1)])
        let skipped = [skip("a.other.invalid", .coveredByOtherProfile), skip("bad_name.example.invalid", .invalidDnsName), skip("v4.example.invalid", .invalidIpv4)]
        let p = pres(profile, s, skipped: skipped)
        XCTAssertEqual(p.endpointStatus(host: "a.other.invalid").label, "Served by another profile (other)")
        XCTAssertEqual(p.endpointStatus(host: "bad_name.example.invalid").label, "Not served (invalid DNS name)")
        XCTAssertEqual(p.endpointStatus(host: "v4.example.invalid").label, "Not served (invalid IPv4 address)")
        XCTAssertEqual(p.endpointStatus(host: "x.elsewhere.invalid").label, "Not served (outside approved zones)")
        let conflict = DnsConflict(zone: "example.invalid", kind: .invalidZone, profileIds: [])
        XCTAssertEqual(pres(profile, s, conflicts: [conflict]).endpointStatus(host: "w.example.invalid").label, "Conflict: example.invalid")
    }

    func testSkippedBannerTitleAndApprovals() {
        let profile = EndpointsFixtures.profile(mapping: .localDns, zones: ["done.invalid"])
        let skipped = [skip("a.x.invalid", .outsideZones, zones: ["x.invalid", "done.invalid"]), skip("b.x.invalid", .outsideZones, zones: ["x.invalid"]), skip("c", .invalidDnsName)]
        XCTAssertEqual(pres(profile, nil, skipped: skipped).skippedBannerTitle, "2 endpoints are not served: approve x.invalid to publish them")
        XCTAssertEqual(pres(profile, nil, skipped: [skip("c", .invalidDnsName)]).skippedBannerTitle, "Hosts skipped by local DNS. Approve a zone to publish them.")

        let suggested = SuggestedDnsZones(zones: ["x.invalid", "done.invalid"], byHost: ["a.x.invalid": ["x.invalid", "done.invalid"]])
        let p = pres(profile, nil, skipped: [skip("covered.y.invalid", .coveredByOtherProfile)])
        XCTAssertEqual(p.availableSuggestedZones(suggested), ["x.invalid"])
        XCTAssertEqual(p.approvableZones(forHost: "a.x.invalid", suggested: suggested), ["x.invalid"])
        XCTAssertEqual(p.approvableZones(forHost: "covered.y.invalid", suggested: SuggestedDnsZones(zones: [], byHost: ["covered.y.invalid": ["y.invalid"]])), [])
        XCTAssertEqual(p.approvableZones(forHost: "w.done.invalid", suggested: suggested), [], "already covered by an approved zone")
        XCTAssertEqual(pres(EndpointsFixtures.profile(mapping: .hosts)).approvableZones(forHost: "a.x.invalid", suggested: suggested), [])
    }

    func testNotServedHosts() {
        let profile = EndpointsFixtures.profile(mapping: .localDns, zones: ["example.invalid"])
        var a = EndpointsFixtures.endpoint; a.host = "A.Example.invalid"
        var b = EndpointsFixtures.endpoint; b.host = "B.Other.invalid"
        XCTAssertEqual(pres(profile).notServedHosts([a, b]), ["b.other.invalid"])
        XCTAssertEqual(pres(EndpointsFixtures.profile(mapping: .hosts)).notServedHosts([a, b]), [])
    }

    func testConflictText() {
        XCTAssertEqual(EndpointsDnsPresentation.conflictText(.init(zone: "z", kind: .ownedByOtherProfile, profileIds: ["a", "b"])),
                       "owned by profile b; switch the zone owner to use it here.")
        XCTAssertEqual(EndpointsDnsPresentation.conflictText(.init(zone: "z", kind: .ownedByOtherProfile, profileIds: [])),
                       "owned by profile unknown; switch the zone owner to use it here.")
        XCTAssertEqual(EndpointsDnsPresentation.conflictText(.init(zone: "z", kind: .claimedByMultiple, profileIds: ["a", "b"])),
                       "claimed by a, b; only one profile may own a zone.")
        XCTAssertEqual(EndpointsDnsPresentation.conflictText(.init(zone: "z", kind: .invalidZone, profileIds: [])), "not a valid private zone.")
    }

    func testLoginTooltipCopy() {
        var o = EndpointsFixtures.option
        XCTAssertEqual(EndpointLoginCopy.revealHelp(o), "Read login from ns/svc-secret (auto-clears after 60s)")
        o.sso = SsoHint(realm: "demo"); o.routeNamespace = "edge"
        XCTAssertEqual(EndpointLoginCopy.revealHelp(o), "Read login from ns/svc-secret and the Keycloak realm users (signs in via Keycloak, realm demo) (auto-clears after 60s) — cross-namespace route ApisixRoute/r: whoever controls namespace edge controls this route")
    }

    func testViewsConstruct() {
        // Smoke: the views must build their bodies without trapping, including secret-bearing states.
        let revealed = try! ClusterDeckJSON.decode(RevealedEndpointLogin.self, from: EndpointsFixtures.revealedJSON)
        let panel = EndpointLoginPanel(revealed: revealed, errorMessage: nil, visibleKeys: ["0:0"], copiedKey: nil, clipboardNote: nil,
                                       onToggleVisible: { _ in }, onCopy: { _, _ in }, onClose: {})
        _ = NSHostingView(rootView: panel)
        for p: PermissionState in [.checking, .permitted, .forbidden, .unknown] {
            _ = NSHostingView(rootView: EndpointLoginButton(option: EndpointsFixtures.option, permission: p, loading: false, isRevealed: false, onClick: {}))
        }
    }
}

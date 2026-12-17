import XCTest
import SwiftUI
@testable import ClusterDeckApp

@MainActor
final class HostsConflictModalTests: XCTestCase {
    private func c(_ host: String, owner: String?, weWin: Bool = false) -> HostnameConflict {
        HostnameConflict(hostname: host, ourIp: "10.0.0.1", otherIp: "10.0.0.2", otherOwner: owner, weWin: weWin)
    }

    func testGroupingFeedsModalOnlyWithRemovableOwners() {
        let groups = HostsConflicts.groupBlocking(
            [c("a.example.invalid", owner: "one"), c("b.example.invalid", owner: "one"), c("c.example.invalid", owner: nil),
             c("d.example.invalid", owner: "lab"), c("e.example.invalid", owner: "x y")],
            currentProfileId: "lab")
        XCTAssertEqual(groups.owners.map(\.ownerId), ["one"])
        XCTAssertEqual(groups.owners.first?.hosts.count, 2)
        XCTAssertEqual(groups.unmanaged.map(\.hostname), ["c.example.invalid"])
    }

    func testModalBuildsForAllShapes() {
        let owned = ConflictGroups(owners: [ConflictOwner(ownerId: "one", hosts: [ShadowedHost(hostname: "a.example.invalid", otherIp: "10.0.0.2")])], unmanaged: [])
        let info = ConflictGroups(owners: [], unmanaged: [ShadowedHost(hostname: "c.example.invalid", otherIp: "10.0.0.3")])
        let profiles = [EndpointsFixtures.profile("one", mapping: .hosts)]
        for (g, busy, err) in [(owned, false, nil), (owned, true, "denied"), (info, false, nil)] as [(ConflictGroups, Bool, String?)] {
            let modal = HostsConflictModal(groups: g, currentProfileName: "Lab", profiles: profiles, busy: busy, error: err, onConfirm: {}, onCancel: {})
            _ = NSHostingView(rootView: modal)
        }
    }

    func testCallbacksAreWiredWithoutAutoConfirm() {
        var confirmed = 0, cancelled = 0
        let modal = HostsConflictModal(groups: ConflictGroups(owners: [], unmanaged: []), currentProfileName: "Lab", profiles: [], busy: false,
                                       onConfirm: { confirmed += 1 }, onCancel: { cancelled += 1 })
        modal.onCancel()
        XCTAssertEqual(confirmed, 0)
        XCTAssertEqual(cancelled, 1)
    }
}

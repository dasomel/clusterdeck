import XCTest
@testable import ClusterDeckApp

final class AccessibilityTextTests: XCTestCase {
    private func step(_ id: RailStepID, _ label: String, _ state: RailStepState, _ detail: String? = nil) -> RailStep {
        RailStep(id: id, label: label, state: state, detail: detail)
    }

    func testSshStepSpeaksReachability() {
        XCTAssertEqual(AccessibilityText.railStep(step(.ssh, "SSH", .warn, "2/3")), "SSH: 2 of 3 hosts reachable")
        XCTAssertEqual(AccessibilityText.railStep(step(.ssh, "SSH", .ok, "1/1")), "SSH: 1 of 1 host reachable")
        XCTAssertEqual(AccessibilityText.railStep(step(.ssh, "SSH", .running, "probing")), "SSH: in progress, probing")
    }

    func testStepStateIsSpokenOnce() {
        XCTAssertEqual(AccessibilityText.railStep(step(.bootstrap, "Bootstrap", .skipped, "skipped")), "Bootstrap: skipped")
        XCTAssertEqual(AccessibilityText.railStep(step(.verify, "Verify", .fail, "failed")), "Verify: failed")
        XCTAssertEqual(AccessibilityText.railStep(step(.verify, "Verify", .ok, "v1.31.0")), "Verify: OK, v1.31.0")
        XCTAssertEqual(AccessibilityText.railStep(step(.kubeconfig, "Kubeconfig", .idle)), "Kubeconfig: not checked")
    }

    func testRailJoinsSteps() {
        XCTAssertEqual(AccessibilityText.rail([step(.discover, "Discover", .ok, "2 hosts"), step(.ssh, "SSH", .fail, "0/2")]),
                       "Workflow. Discover: OK, 2 hosts. SSH: 0 of 2 hosts reachable")
    }

    func testProgressAndMeterState() {
        XCTAssertEqual(AccessibilityText.progressState(.warn), "warning")
        XCTAssertEqual(AccessibilityText.progressState(.running), "in progress")
        XCTAssertEqual(AccessibilityText.meter(value: 12, max: 8, over: true), "12 of 8, over limit")
        XCTAssertEqual(AccessibilityText.meter(value: 4, max: 8, over: false), "4 of 8")
    }

    func testBadgeBannerAndCellText() {
        XCTAssertEqual(AccessibilityText.attentionCount(1), "1 item needs attention")
        XCTAssertEqual(AccessibilityText.attentionCount(3), "3 items need attention")
        XCTAssertEqual(AccessibilityText.banner(.error, "Connect failed"), "Error: Connect failed")
        XCTAssertEqual(AccessibilityText.field("Disk", "—"), "Disk: not available")
        XCTAssertEqual(AccessibilityText.field("Disk", "60 GiB"), "Disk: 60 GiB")
    }
}

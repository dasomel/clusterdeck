import XCTest
@testable import ClusterDeckApp

@MainActor
final class EndpointsZonesTests: XCTestCase {
    private var mock: MockBackend!
    private var model: EndpointsModel!
    private var log: StatusLog!

    override func setUp() async throws {
        mock = MockBackend()
        log = StatusLog()
        let l = log!
        model = EndpointsModel(api: ClusterDeckAPI(backend: mock), pushStatus: { l.record($0, $1, $2) })
    }

    private let epJSON = #"{"id":"e1","host":"app.example.invalid","ip":"192.0.2.10","source":"ingress","resource_name":"r"}"#

    private func syncJSON(conflicts: String = "[]", skipped: String = "null", dnsConflicts: String = "null", success: Bool = true, warning: String = "null") -> String {
        #"{"success":\#(success),"endpoints_count":1,"hosts_count":2,"endpoints":[\#(epJSON)],"message":"done","warning":\#(warning),"conflicts":\#(conflicts),"dns_conflicts":\#(dnsConflicts),"skipped_hosts":\#(skipped),"dns_prompted":null}"#
    }

    private func conflict(_ host: String, owner: String?, weWin: Bool = false) -> String {
        let o = owner.map { "\"\($0)\"" } ?? "null"
        return #"{"hostname":"\#(host)","our_ip":"10.0.0.1","other_ip":"10.0.0.2","other_owner":\#(o),"we_win":\#(weWin)}"#
    }

    func testSuggestedZonesLoadAndClear() async {
        mock.stub("suggest_dns_zones", json: #"{"zones":["example.invalid"],"by_host":{"app.example.invalid":["example.invalid"]}}"#)
        await model.loadSuggestedZones(hosts: ["app.example.invalid"])
        XCTAssertEqual(model.suggestedZones?.zones, ["example.invalid"])
        await model.loadSuggestedZones(hosts: [])
        XCTAssertNil(model.suggestedZones)
    }
}

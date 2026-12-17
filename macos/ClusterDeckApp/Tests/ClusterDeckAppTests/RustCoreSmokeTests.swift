import XCTest
@testable import ClusterDeckApp

/// Pure core commands only (no filesystem, process or network access).
final class RustCoreSmokeTests: XCTestCase {
    func testAppInfoAndSuggestZonesThroughRealCore() async throws {
        let api = ClusterDeckAPI(backend: RustBackend())
        let info = try await api.getAppInfo()
        XCTAssertEqual(info.name, "ClusterDeck")
        let z = try await api.suggestDnsZones(["my_node.a.local.example.invalid"])
        XCTAssertTrue(z.byHost.keys.contains("my_node.a.local.example.invalid") || z.byHost.isEmpty)
    }

    func testUnknownCommandSurfacesRawMessage() async {
        do { _ = try await RustBackend().invoke(command: "nope", argsJson: "{}"); XCTFail() }
        catch let e as APIError { XCTAssertTrue(e.message.contains("unknown command")) }
        catch { XCTFail("\(error)") }
    }
}

import XCTest
@testable import ClusterDeckApp

@MainActor
final class SettingsTests: XCTestCase {
    private let apps = #"{"browsers":[{"bundle_id":"org.example.browser","name":"Browser","path":"/Applications/B.app"}],"terminals":[{"bundle_id":"org.example.term","name":"Term","path":"/Applications/T.app"}]}"#

    private func make(_ mock: MockBackend) -> (SettingsModel, StatusStore) {
        let status = StatusStore()
        return (SettingsModel(api: ClusterDeckAPI(backend: mock), status: status), status)
    }

    func testLoadPopulatesSettingsAndApps() async {
        let mock = MockBackend()
        mock.stub("get_app_settings", json: #"{"browser":"org.example.browser","terminal":null}"#)
        mock.stub("list_installed_apps", json: apps)
        let (model, _) = make(mock)
        await model.load()
        XCTAssertEqual(model.settings.browser, "org.example.browser")
        XCTAssertNil(model.settings.terminal)
        XCTAssertEqual(model.apps.terminals.map(\.bundleId), ["org.example.term"])
        XCTAssertFalse(model.loading)
    }

    func testLoadFailurePushesError() async {
        let mock = MockBackend()
        mock.stubError("get_app_settings", message: "nope")
        let (model, status) = make(mock)
        await model.load()
        XCTAssertEqual(status.statusMessage?.type, .error)
        XCTAssertEqual(status.statusMessage?.title, "Failed to load settings")
        XCTAssertEqual(status.statusMessage?.details, ["nope"])
    }

    func testSaveSendsBothKeysAndReportsSuccess() async {
        let mock = MockBackend()
        let (model, status) = make(mock)
        await model.setTerminal("org.example.term")
        XCTAssertEqual(model.settings.terminal, "org.example.term")
        XCTAssertEqual(status.statusMessage?.title, "Settings saved")
        let call = mock.calls.last { $0.command == "set_app_settings" }
        XCTAssertTrue(call?.argsJson.contains(#""browser":null"#) ?? false)
        XCTAssertTrue(call?.argsJson.contains("org.example.term") ?? false)
    }

    func testSaveFailureRollsBack() async {
        let mock = MockBackend()
        mock.stubError("set_app_settings", message: "denied")
        let (model, status) = make(mock)
        await model.setBrowser("org.example.browser")
        XCTAssertNil(model.settings.browser)
        XCTAssertEqual(status.statusMessage?.title, "Failed to save settings")
    }

    func testMissingAppStaysVisible() async throws {
        let choices = try ClusterDeckJSON.decoder.decode(InstalledApps.self, from: Data(apps.utf8))
        XCTAssertTrue(SettingsModel.isMissing("org.example.gone", in: choices.browsers))
        XCTAssertFalse(SettingsModel.isMissing("org.example.browser", in: choices.browsers))
        XCTAssertFalse(SettingsModel.isMissing(nil, in: choices.browsers))
    }
}

import Foundation

/// Version label source: the bundle's ClusterDeckVersion (set by the packaging script; unlike
/// CFBundleShortVersionString it keeps a pre-release suffix), with the
/// core's `get_app_info` as the fallback (e.g. `swift run` has no Info.plist).
enum AppVersion {
    static var bundleVersion: String? {
        let v = Bundle.main.object(forInfoDictionaryKey: "ClusterDeckVersion") as? String
        return (v?.isEmpty ?? true) ? nil : v
    }

    static func current(api: ClusterDeckAPI) async -> String {
        if let v = bundleVersion { return v }
        return (try? await api.getAppInfo().version) ?? "—"
    }
}

import AppKit
import SwiftUI
import XCTest
@testable import ClusterDeckApp

/// Renders the README screenshots from fictional fixtures (documentation addresses, `*.example.test`).
/// Opt-in: `scripts/gen-screenshots.sh`. Everything goes through `MockBackend`, so no real profile,
/// process or network access happens.
@MainActor
final class ScreenshotTests: XCTestCase {
    private static let window = CGSize(width: 1360, height: 820)

    private var version = ""

    func testGenerateScreenshots() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CLUSTERDECK_SCREENSHOTS"] == "1",
                          "set CLUSTERDECK_SCREENSHOTS=1 (scripts/gen-screenshots.sh)")
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.prohibited)
        let previousText = OverviewModel.checkedText
        OverviewModel.checkedText = { _ in "9:41:00 AM" }
        defer { OverviewModel.checkedText = previousText }
        // Card open state and the section are persisted in the test runner's defaults.
        UserDefaults.standard.removeObject(forKey: CollapsedCards.storageKey)
        defer { UserDefaults.standard.removeObject(forKey: SectionStore.storageKey) }
        defer { NSApp.appearance = nil }

        let root = URL(fileURLWithPath: #filePath).appendingPathComponent("../../../../..").standardizedFileURL
        let out = root.appendingPathComponent("docs/screenshots")
        let cargo = try String(contentsOf: root.appendingPathComponent("Cargo.toml"), encoding: .utf8)
        version = try XCTUnwrap(cargo.firstMatch(of: /(?m)^version = "([^"]+)"/).map { String($0.1) })
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)

        for (suffix, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            NSApp.appearance = NSAppearance(named: appearance)
            func save(_ name: String, _ view: some View, size: CGSize = Self.window) async throws {
                let data = try await render(view, size: size, appearance: appearance)
                try data.write(to: out.appendingPathComponent("\(name)-\(suffix).png"))
            }

            let dashboard = await fixture(section: .clusters)
            try await save("dashboard", shell(dashboard))

            let palette = await fixture(section: .clusters)
            palette.section.paletteOpen = true
            try await save("command-palette", shell(palette))

            let overview = await fixture(section: .overview)
            try await save("overview", shell(overview))

            let doctor = await fixture(section: .clusters)
            let failing = try XCTUnwrap(doctor.profiles.profiles.first { $0.id == "staging-lab" })
            let session = doctor.sessions.session(for: failing)
            session.doctorReport = try ClusterDeckJSON.decode(DoctorReport.self, from: Self.doctorJSON)
            try await save("connection-doctor",
                           DoctorSheet(session: session, profileName: failing.name).clusterDeckEnvironment(doctor),
                           size: CGSize(width: 560, height: 600))
        }
    }

    private func shell(_ stores: AppStores) -> some View {
        MainWindow(versionOverride: version).clusterDeckEnvironment(stores)
    }

    /// Stores loaded from the mock, with session evidence for a healthy and a failing cluster.
    private func fixture(section: AppSection) async -> AppStores {
        let mock = MockBackend()
        let profiles = (try? ClusterDeckJSON.encodeToString(Self.profiles)) ?? "[]"
        mock.stub("list_profiles", json: profiles)
        mock.stub("list_invalid_profiles_cmd", json: "[]")
        mock.stub("endpoint_login_options", json: "[]")
        mock.stub("discover_cluster_cas_cmd", json: "[]")
        mock.stub("discover_inventory", json: Self.inventoryJSON)
        mock.stub("get_hosts_file_status", json: #"{"managed_by_profile":true,"is_synced":true,"active_entries":[],"pending_entries":[],"conflicts":[]}"#)
        mock.setHandler { command, args in
            guard command == "get_profile_status" else { return nil }
            if args.contains("demo-k3s") { return .success(Self.healthyStatusJSON) }
            if args.contains("staging-lab") { return .success(Self.failingStatusJSON) }
            return nil
        }
        let stores = AppStores(api: ClusterDeckAPI(backend: mock))
        stores.section.setSection(section)
        await stores.profiles.reload()
        await stores.inventory.refresh()
        stores.profiles.select("demo-k3s")

        if let healthy = stores.profiles.profiles.first(where: { $0.id == "demo-k3s" }) {
            let session = stores.sessions.session(for: healthy)
            session.lastResult = SessionResult(
                hosts: healthy.hosts.map { HostStageResult(host: $0.name, reachable: true, detail: "") },
                endpoints: Self.endpoints)
            session.tab = "endpoints"
        }
        return stores
    }

    /// An off-screen AppKit window, because `ImageRenderer` cannot draw lists, scroll views or text fields.
    private func render(_ view: some View, size: CGSize, appearance: NSAppearance.Name) async throws -> Data {
        let host = NSHostingView(rootView: view
            .frame(width: size.width, height: size.height)
            .background(CD.bg))
        host.frame = CGRect(origin: .zero, size: size)
        let window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -20_000, y: -20_000), size: size),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: appearance)
        window.contentView = host
        window.orderFrontRegardless()
        defer { window.close() }
        // Lets `.task` loads and transitions finish.
        try await Task.sleep(for: .milliseconds(1500))
        host.layoutSubtreeIfNeeded()
        redrawListSelection(in: host, appearance: appearance)

        let scale = 2
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width) * scale, pixelsHigh: Int(size.height) * scale,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        rep.size = size
        host.cacheDisplay(in: host.bounds, to: rep)
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    /// `cacheDisplay` cannot composite the sidebar's selection material (it comes out solid black), so it is
    /// swapped for the flat unfocused selection fill AppKit uses.
    private func redrawListSelection(in view: NSView, appearance: NSAppearance.Name) {
        if let row = view as? NSTableRowView {
            for effect in row.subviews.compactMap({ $0 as? NSVisualEffectView }) {
                let fill = NSView(frame: effect.frame.insetBy(dx: 10, dy: 0))
                fill.wantsLayer = true
                NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                    fill.layer?.backgroundColor = NSColor.unemphasizedSelectedContentBackgroundColor.cgColor
                }
                fill.layer?.cornerRadius = CD.Radius.md
                row.replaceSubview(effect, with: fill)
            }
        }
        view.subviews.forEach { redrawListSelection(in: $0, appearance: appearance) }
    }

    // MARK: fixtures (fictional names, RFC 5737 addresses, RFC 2606 domains)

    private static func profile(_ id: String, _ hosts: [(String, String)], mapping: HostMapping = .off) -> Profile {
        Profile(id: id, name: id, hosts: hosts.map { Host(name: $0.0, address: $0.1, user: "ops") },
                kubeconfig: KubeconfigSource(remotePath: "/etc/rancher/k3s/k3s.yaml", controlPlane: hosts[0].0,
                                             localPath: "/Users/demo/.clusterdeck/kubeconfig/\(id).yaml", context: id),
                hostMapping: mapping)
    }

    private static let profiles = [
        profile("demo-k3s", [("cp1", "192.0.2.10"), ("worker1", "192.0.2.11"), ("worker2", "192.0.2.12")], mapping: .hosts),
        profile("staging-lab", [("cp1", "198.51.100.20"), ("worker1", "198.51.100.21")]),
        profile("edge-sandbox", [("node1", "192.0.2.40")]),
    ]

    private static let endpoints = [
        ("argocd", "Ingress", "argocd-server"), ("grafana", "ApisixRoute", "grafana"), ("registry", "Gateway", "registry"),
    ].map { name, source, service in
        DiscoveredEndpoint(host: "\(name).demo.example.test", ip: "192.0.2.10", source: source,
                           resourceName: name, backendService: service)
    }

    nonisolated private static let healthyStatusJSON = #"{"ssh":true,"kubeconfig":true,"kubernetes":true,"node_count":3,"kubernetes_version":"v1.33.1+k3s1","api_endpoint":"https://192.0.2.10:6443"}"#
    nonisolated private static let failingStatusJSON = #"{"ssh":true,"kubeconfig":true,"kubernetes":false,"api_endpoint":"https://198.51.100.20:6443"}"#

    private static let doctorJSON = #"""
    {"profile_id":"staging-lab","generated_at":"2026-01-15T09:41:00Z","hops":[
    {"hop":"vm","status":"skipped","summary":"Remote hosts; no local VM to check","detail":null,"fixes":[]},
    {"hop":"ssh","status":"ok","summary":"2 of 2 hosts reachable","detail":null,"fixes":[]},
    {"hop":"kubeconfig","status":"ok","summary":"Kubeconfig present with context staging-lab","detail":null,"fixes":[]},
    {"hop":"api","status":"fail","summary":"Kubernetes API did not answer","detail":"dial tcp 198.51.100.20:6443: connect: connection refused","fixes":[{"action":"fetch_kubeconfig","label":"Fetch kubeconfig","confirm":false},{"action":"connect","label":"Connect / Sync","confirm":true}]},
    {"hop":"dns","status":"skipped","summary":"Host name mapping is off","detail":null,"fixes":[]}]}
    """#

    private static let inventoryJSON: String = {
        let machines = [("demo-k3s-cp1", "demo-k3s", "192.0.2.10"), ("demo-k3s-worker1", "demo-k3s", "192.0.2.11"),
                        ("demo-k3s-worker2", "demo-k3s", "192.0.2.12"), ("edge-sandbox-node1", "edge-sandbox", "192.0.2.40")]
            .map { name, env, ip in
                #"{"id":"\#(name)","name":"\#(name)","runtime":"lima","environment":"\#(env)","state":"running","cpu":2,"memory_gib":4,"ips":["\#(ip)"],"kubernetes":"k3s"}"#
            }.joined(separator: ",")
        return #"{"mode":"demo","timestamp":"2026-01-15T09:41:00Z","host":{"platform":"macos","architecture":"arm64","cpu":12,"memory_gib":32},"machines":[\#(machines)],"providers":[{"id":"lima","label":"Lima","status":"ok"},{"id":"colima","label":"Colima","status":"ok"}],"summary":{"running":4,"cpu":8,"memory_gib":16,"disk_gib":160,"unknown_resources":0,"warnings":[]}}"#
    }()
}

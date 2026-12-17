import Foundation
@testable import ClusterDeckApp

/// Deterministic replacement for `Task.sleep`: sleepers wait until `advance()`.
final class ControlledSleeper: @unchecked Sendable {
    private let lock = NSLock()
    private var waiters: [(id: Int, duration: Duration, cont: CheckedContinuation<Void, Error>)] = []
    private var nextId = 0
    private(set) var requested: [Duration] = []

    var sleeper: EndpointsSleeper { { [self] d in try await self.sleep(d) } }

    var pendingCount: Int { lock.withLock { waiters.count } }

    private func sleep(_ d: Duration) async throws {
        let id = lock.withLock { () -> Int in nextId += 1; requested.append(d); return nextId }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                lock.withLock { waiters.append((id, d, c)) }
            }
        } onCancel: {
            let w = lock.withLock { () -> CheckedContinuation<Void, Error>? in
                guard let i = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: i).cont
            }
            w?.resume(throwing: CancellationError())
        }
    }

    /// Resumes every sleeper whose duration is `<= d`.
    func advance(by d: Duration) {
        let due = lock.withLock { () -> [CheckedContinuation<Void, Error>] in
            let due = waiters.filter { $0.duration <= d }
            waiters.removeAll { $0.duration <= d }
            return due.map(\.cont)
        }
        due.forEach { $0.resume() }
    }

    func waitForSleepers(_ n: Int) async {
        for _ in 0..<500 where pendingCount < n { await Task.yield(); try? await Task.sleep(for: .milliseconds(1)) }
    }
}

/// Backend whose `gatedCommand` suspends until `release()`; everything else answers from `inner`.
final class GatedBackend: ClusterDeckBackend, @unchecked Sendable {
    let inner: MockBackend
    let gatedCommand: String
    private let lock = NSLock()
    private var waiter: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var entered = false

    init(inner: MockBackend, gatedCommand: String) { self.inner = inner; self.gatedCommand = gatedCommand }

    func invoke(command: String, argsJson: String) async throws -> String {
        if command == gatedCommand {
            lock.withLock { entered = true }
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { () -> Bool in
                    if released { return true }
                    waiter = c
                    return false
                }
                if resumeNow { c.resume() }
            }
        }
        return try await inner.invoke(command: command, argsJson: argsJson)
    }

    func waitUntilEntered() async {
        for _ in 0..<500 where !lock.withLock({ entered }) { try? await Task.sleep(for: .milliseconds(1)) }
    }

    func release() {
        let w = lock.withLock { () -> CheckedContinuation<Void, Never>? in released = true; defer { waiter = nil }; return waiter }
        w?.resume()
    }
}

enum EndpointsFixtures {
    static let optionJSON = #"{"endpoint_id":"e1","route_namespace":"ns","route_resource":"ApisixRoute/r","host":"app.example.invalid","namespace":"ns","service_name":"svc","secret_name":"svc-secret","sso":null}"#
    static let revealedJSON = #"{"endpoint_id":"e1","route_namespace":"ns","route_resource":"ApisixRoute/r","host":"app.example.invalid","namespace":"ns","service_name":"svc","groups":[{"label":"Admin","namespace":"ns","secret_name":"svc-secret","accounts":[{"label":"admin","key":null,"username":"admin","password":"not-a-real-secret"}],"error":null}]}"#

    static let endpoint = DiscoveredEndpoint(id: "e1", host: "app.example.invalid", ip: "192.0.2.10", source: "ingress", resourceName: "r", backendService: "svc", backendUpstream: nil, ssoOidc: nil)

    static func profile(_ id: String = "lab", mapping: HostMapping = .hosts, zones: [String] = []) -> Profile {
        Profile(id: id, name: "Lab \(id)", hosts: [Host(name: "cp1", address: "10.0.0.5", user: "ops")], hostMapping: mapping, approvedDnsZones: zones)
    }

    static func inputs(profile: String = "lab", visible: Bool = true, endpoints: [DiscoveredEndpoint] = [endpoint]) -> EndpointsModel.Inputs {
        .init(profileId: profile, isVisible: visible, endpoints: endpoints)
    }

    static let option: EndpointLoginOption = try! ClusterDeckJSON.decode(EndpointLoginOption.self, from: optionJSON)
}

/// Collects banner messages pushed by the model.
@MainActor final class StatusLog {
    var entries: [(kind: StatusMessage.Kind, title: String, details: [String]?)] = []
    func record(_ k: StatusMessage.Kind, _ t: String, _ d: [String]?) { entries.append((k, t, d)) }
}

/// Collects pasteboard writes.
@MainActor final class PasteboardLog {
    var writes: [String] = []
    var succeeds = true
}

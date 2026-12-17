import Foundation

/// Port of src/lib/rail.ts.
enum RailStepID: String, Sendable, Hashable, CaseIterable { case discover, bootstrap, ssh, kubeconfig, verify }

enum RailStepState: String, Sendable, Hashable { case idle, running, ok, warn, fail, skipped }

struct RailStep: Sendable, Hashable, Identifiable {
    var id: RailStepID
    var label: String
    var state: RailStepState
    var detail: String?
}

enum Rail {
    private static let labels: [RailStepID: String] = [
        .discover: "Discover", .bootstrap: "Bootstrap", .ssh: "SSH", .kubeconfig: "Kubeconfig", .verify: "Verify",
    ]

    static func derive(profile: Profile?, lastResult: SessionResult?, status: VerificationResult?, busy: Bool = false) -> [RailStep] {
        func step(_ id: RailStepID, _ state: RailStepState, _ detail: String? = nil) -> RailStep {
            RailStep(id: id, label: labels[id]!, state: state, detail: detail)
        }
        guard let profile else { return RailStepID.allCases.map { step($0, .idle) } }

        // Kubeconfig/Verify come from the latest verification measured this session, else the persisted
        // status. A probe-only Test leaves lastResult.verification nil, so it never overrides them.
        let verification = lastResult?.verification ?? status
        // A result with no host rows (endpoint scan before any probe) has not measured SSH.
        let probed = lastResult.map { !$0.hosts.isEmpty } ?? false
        let hostCount = profile.hosts.count

        var discoverState: RailStepState = hostCount > 0 ? .ok : .warn
        let discoverDetail = Format.count(hostCount, "host")
        if busy && lastResult == nil { discoverState = .running }

        var bootstrapState: RailStepState = .idle
        var bootstrapDetail: String?
        if !profile.bootstrap.enabled {
            bootstrapState = .skipped; bootstrapDetail = "skipped"
        } else if busy {
            bootstrapState = .running; bootstrapDetail = "running"
        } else if let last = lastResult, probed {
            let unreachable = last.hosts.filter { !$0.reachable }.count
            if unreachable == 0 && hostCount > 0 {
                bootstrapState = .ok; bootstrapDetail = "ready"
            } else {
                bootstrapState = .warn; bootstrapDetail = "\(unreachable) unreachable"
            }
        }

        var sshState: RailStepState = .idle
        var sshDetail: String?
        if busy {
            sshState = .running; sshDetail = "probing"
        } else if let last = lastResult, probed {
            let reachable = last.hosts.filter(\.reachable).count
            sshDetail = "\(reachable)/\(hostCount)"
            if reachable == hostCount && hostCount > 0 { sshState = .ok }
            else if reachable > 0 { sshState = .warn }
            else if hostCount > 0 { sshState = .fail }
        } else if verification?.ssh == true {
            sshState = .ok; sshDetail = "\(hostCount)/\(hostCount)"
        }

        var kubeconfigState: RailStepState = .idle
        var kubeconfigDetail: String?
        if profile.kubeconfig == nil {
            kubeconfigState = .skipped; kubeconfigDetail = "none"
        } else if busy {
            kubeconfigState = .running; kubeconfigDetail = "fetching"
        } else if verification?.kubeconfig == true {
            kubeconfigState = .ok; kubeconfigDetail = "synced"
        } else if verification != nil {
            kubeconfigState = .warn; kubeconfigDetail = "not synced"
        }

        var verifyState: RailStepState = .idle
        var verifyDetail: String?
        if profile.kubeconfig == nil {
            verifyState = .skipped; verifyDetail = "none"
        } else if busy {
            verifyState = .running; verifyDetail = "verifying"
        } else if let v = verification, v.kubernetes {
            verifyState = .ok; verifyDetail = v.kubernetesVersion ?? "verified"
        } else if verification != nil {
            verifyState = .fail; verifyDetail = "failed"
        }

        return [
            step(.discover, discoverState, discoverDetail),
            step(.bootstrap, bootstrapState, bootstrapDetail),
            step(.ssh, sshState, sshDetail),
            step(.kubeconfig, kubeconfigState, kubeconfigDetail),
            step(.verify, verifyState, verifyDetail),
        ]
    }
}

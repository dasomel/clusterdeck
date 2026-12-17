import Foundation

/// Port of src/lib/attention.ts.
struct AttentionItem: Sendable, Hashable, Identifiable {
    enum Severity: String, Sendable, Hashable { case warn, fail }
    enum Target: String, Sendable, Hashable { case clusters, infrastructure }

    var id: String
    var severity: Severity
    var message: String
    var target: Target
    var profileId: String?
}

enum Attention {
    static func derive(profiles: [Profile], statuses: [String: VerificationResult?], inventory: Inventory?) -> [AttentionItem] {
        var items: [AttentionItem] = []

        for p in profiles {
            if p.hosts.isEmpty {
                items.append(.init(id: "profile-\(p.id)-no-hosts", severity: .warn, message: "\(p.name): No hosts configured", target: .clusters, profileId: p.id))
                continue
            }
            if let entry = statuses[p.id], let st = entry {
                if !st.ssh {
                    items.append(.init(id: "profile-\(p.id)-ssh-unreachable", severity: .fail, message: "\(p.name): SSH unreachable on hosts", target: .clusters, profileId: p.id))
                } else if p.kubeconfig != nil && !st.kubernetes {
                    items.append(.init(id: "profile-\(p.id)-k8s-unverified", severity: .warn, message: "\(p.name): Kubernetes API verification failed", target: .clusters, profileId: p.id))
                }
            }
        }

        if let inventory {
            for m in inventory.machines where m.state.lowercased() == "stale" {
                items.append(.init(id: "machine-stale-\(m.id)", severity: .warn, message: "Vagrant \"\(m.name)\" is a stale cached entry", target: .infrastructure))
            }
            let host = inventory.host, sum = inventory.summary
            if let mem = host.memoryGib, sum.memoryGib > mem {
                items.append(.init(id: "infra-memory-over-allocated", severity: .warn, message: "Allocated memory \(Format.formatNum(sum.memoryGib)) GiB exceeds host \(Format.formatNum(mem)) GiB", target: .infrastructure))
            }
            if let cpu = host.cpu, sum.cpu > cpu {
                items.append(.init(id: "infra-cpu-over-allocated", severity: .warn, message: "Allocated CPU \(Format.formatNum(sum.cpu)) cores exceeds host \(Format.formatNum(cpu)) cores", target: .infrastructure))
            }
            for p in inventory.providers where p.status.lowercased() == "error" {
                let msg = (p.message?.isEmpty ?? true) ? "Discovery error" : p.message!
                items.append(.init(id: "provider-error-\(p.id)", severity: .fail, message: "Provider \(p.label): \(msg)", target: .infrastructure))
            }
        }
        return items
    }
}

import Foundation

/// Port of src/lib/hostsConflicts.ts.
struct ShadowedHost: Sendable, Hashable { var hostname: String; var otherIp: String }

struct ConflictOwner: Sendable, Hashable { var ownerId: String; var hosts: [ShadowedHost] }

struct ConflictGroups: Sendable, Hashable {
    var owners: [ConflictOwner]
    /// Conflicting lines that are not ClusterDeck blocks; shown as info only, never removed.
    var unmanaged: [ShadowedHost]
}

enum HostsConflicts {
    /// Mirrors services/validate.rs::is_safe_profile_id. The core re-checks.
    static func isSafeProfileId(_ id: String) -> Bool {
        guard !id.isEmpty, id.count <= 64 else { return false }
        return id.unicodeScalars.allSatisfy { s in
            (s.value >= 48 && s.value <= 57) || (s.value >= 65 && s.value <= 90) || (s.value >= 97 && s.value <= 122) || s == "_" || s == "-"
        }
    }

    /// Groups the conflicts where another entry shadows ours (`weWin == false`) by owning profile. The
    /// current profile and malformed ids are excluded so the dialog can never offer to remove our own
    /// block or an unvalidated target.
    static func groupBlocking(_ conflicts: [HostnameConflict], currentProfileId: String) -> ConflictGroups {
        var order: [String] = []
        var byOwner: [String: [ShadowedHost]] = [:]
        var unmanaged: [ShadowedHost] = []
        for c in conflicts where !c.weWin {
            let entry = ShadowedHost(hostname: c.hostname, otherIp: c.otherIp)
            guard let owner = c.otherOwner else { unmanaged.append(entry); continue }
            if owner == currentProfileId || !isSafeProfileId(owner) { continue }
            if byOwner[owner] == nil { order.append(owner) }
            byOwner[owner, default: []].append(entry)
        }
        return ConflictGroups(owners: order.map { ConflictOwner(ownerId: $0, hosts: byOwner[$0]!) }, unmanaged: unmanaged)
    }

    static func hasBlocking(_ g: ConflictGroups) -> Bool { !g.owners.isEmpty || !g.unmanaged.isEmpty }
}

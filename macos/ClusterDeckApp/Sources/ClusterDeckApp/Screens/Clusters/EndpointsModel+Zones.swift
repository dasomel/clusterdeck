import Foundation

extension EndpointsModel {
    /// Replaces `suggestedZones` for the hosts local DNS does not yet cover. The scan / hosts-file /
    /// zone-approval flows live in `ClusterSession`, which owns the cluster-level state.
    func loadSuggestedZones(hosts: [String]) async {
        suggestGen += 1
        let gen = suggestGen
        guard !hosts.isEmpty else { suggestedZones = nil; return }
        let res = try? await api.suggestDnsZones(hosts)
        guard gen == suggestGen else { return }
        if suggestedZones != res { suggestedZones = res }
    }
}

import SwiftUI

struct EndpointsTab: View {
    var profile: Profile
    var isVisible: Bool
    var lastResult: SessionResult?
    var hostsStatus: HostsFileStatus?
    var discoveringEndpoints: Bool
    var syncingHosts: Bool
    var clearingHosts: Bool
    var onScan: () -> Void
    var onSync: () -> Void
    var onClear: () -> Void
    var dnsConflicts: [DnsConflict]
    var dnsSkipped: [DnsSkippedHost]
    var dnsStatus: LocalDnsStatus?
    var approvingZone: String?
    var onApproveZone: (String) -> Void
    var onResolveConflicts: () -> Void
    var onOpenUrl: (String) -> Void

    @Environment(\.api) private var api
    @State private var model = EndpointsModel()

    private var endpoints: [DiscoveredEndpoint] { lastResult?.endpoints ?? [] }
    private var isSynced: Bool { hostsStatus?.isSynced ?? false }
    private var conflicts: [HostnameConflict] { hostsStatus?.conflicts ?? [] }
    private var dns: EndpointsDnsPresentation {
        .init(profile: profile, dnsStatus: dnsStatus, dnsConflicts: dnsConflicts, dnsSkipped: dnsSkipped)
    }
    private var inputs: EndpointsModel.Inputs { .init(profileId: profile.id, isVisible: isVisible, endpoints: endpoints) }
    private var notServedKey: String { dns.notServedHosts(endpoints).joined(separator: "\n") }

    var body: some View {
        let dns = self.dns
        ScrollView {
            VStack(alignment: .leading, spacing: CD.Space.s4) {
                resolutionCard(dns)
                nodeAliasesCard(dns)
                discoveredCard(dns)
            }
            .padding(CD.Space.s1)
        }
        .onChange(of: inputs, initial: true) {
            model.api = api
            model.update(inputs)
        }
        .task(id: notServedKey) {
            await model.loadSuggestedZones(hosts: notServedKey.isEmpty ? [] : notServedKey.components(separatedBy: "\n"))
        }
        .onDisappear { model.teardown() }
    }

    // MARK: name resolution

    private func resolutionCard(_ dns: EndpointsDnsPresentation) -> some View {
        let isLocalDns = dns.isLocalDns
        return CDCollapsibleCard(id: "endpoints.resolution") {
            HStack(spacing: CD.Space.s2) {
                Text("Name resolution")
                CDPill(dns.modeLabel, variant: profile.hostMapping == .off ? .idle : .ok)
                if isLocalDns {
                    let running = dns.isResponderRunning
                    CDPill(
                        dnsStatus != nil && running
                            ? "Responder running (pid \(dnsStatus?.pid ?? 0)) · gen \(dnsStatus?.generation ?? 0)"
                            : "Local DNS responder not running",
                        variant: running && dnsStatus?.lastError == nil ? .ok : .warn)
                } else {
                    CDPill(isSynced ? "/etc/hosts Synced" : "Not in /etc/hosts", variant: isSynced ? .ok : .warn)
                }
            }
        } actions: {
            HStack(spacing: 6) {
                Button(action: onScan) { CDBusyLabel(title: "Scan Endpoints", systemImage: "arrow.clockwise", busy: discoveringEndpoints) }
                    .buttonStyle(.cdSecondaryCompact)
                    .disabled(discoveringEndpoints)
                    .help("Scan cluster for Ingresses, ApisixRoutes, and Gateways")
                if isLocalDns || isSynced {
                    Button(action: onClear) {
                        Label(isLocalDns ? "Remove from local DNS" : "Clear /etc/hosts", systemImage: "trash")
                    }
                    .buttonStyle(.cdDangerCompact)
                    .disabled(clearingHosts)
                    .help(isLocalDns ? "Remove this profile's zones from local DNS" : "Remove this profile's block from /etc/hosts")
                }
                Button(action: onSync) {
                    CDBusyLabel(title: isLocalDns ? "Sync to local DNS" : "Sync to /etc/hosts", systemImage: "doc.text", busy: syncingHosts)
                }
                .buttonStyle(.cdPrimaryCompact)
                .disabled(syncingHosts || profile.hostMapping == .off)
                .help(profile.hostMapping == .off
                      ? "Select Hosts or Local DNS in profile settings before syncing"
                      : isLocalDns
                        ? "Publish cluster endpoints and node aliases through local DNS (may require admin approval)"
                        : "Write cluster endpoints and profile hosts to /etc/hosts (requires admin approval)")
            }
            .fixedSize(horizontal: true, vertical: false)
        } content: {
            VStack(alignment: .leading, spacing: CD.Space.s2) {
                if isLocalDns {
                    Text("Names are answered by the ClusterDeck local DNS responder via /etc/resolver. Nothing is written to /etc/hosts for this profile.")
                        .font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                    if let lastError = dnsStatus?.lastError { CDInlineBanner(text: lastError, kind: .error) }
                    VStack(spacing: 0) {
                        ForEach(dns.zoneRows, id: \.zone) { r in
                            hostRow {
                                Text(r.zone).font(CD.Typo.monoBody).foregroundStyle(CD.textPrimary).textSelection(.enabled)
                            } trailing: {
                                CDTag(r.state)
                                Text("\(r.records) record(s)").font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                            }
                        }
                    }
                    let available = dns.availableSuggestedZones(model.suggestedZones)
                    if !available.isEmpty {
                        HStack(spacing: CD.Space.s2) {
                            Text("Suggested zones:").font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                            ForEach(available, id: \.self) { zone in approveButton(zone) }
                        }
                    }
                } else {
                    Text("Maps *.\(profile.id).\(nodeAliasDomain) node aliases and discovered Ingress/APISIX/Gateway hosts into /etc/hosts.")
                        .font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                }

                if isLocalDns && !dnsConflicts.isEmpty {
                    banner(title: "Local DNS is not serving these zones.") {
                        ForEach(dnsConflicts, id: \.self) { c in
                            (Text(c.zone).font(CD.Typo.monoBody) + Text(": \(EndpointsDnsPresentation.conflictText(c))"))
                        }
                    }
                }
                if isLocalDns && !dnsSkipped.isEmpty {
                    banner(title: dns.skippedBannerTitle) {
                        ForEach(dnsSkipped, id: \.self) { s in
                            (Text(s.host).font(CD.Typo.monoBody) + Text(" (\(s.reason))"))
                        }
                    }
                }
                if !isLocalDns && !conflicts.isEmpty {
                    banner(title: "Duplicate hostnames in /etc/hosts. The first entry wins, so the other cluster may answer.") {
                        ForEach(Array(conflicts.enumerated()), id: \.offset) { _, c in
                            (Text(c.hostname).font(CD.Typo.monoBody)
                                + Text(" is also mapped by \(c.otherOwner.map { "profile \($0)" } ?? "an unmanaged /etc/hosts line") → ")
                                + Text(c.otherIp).font(CD.Typo.monoBody)
                                + Text("; \(c.weWin ? "this profile wins" : "this profile loses") (ours: \(c.ourIp))."))
                        }
                        Text("Clear the other profile's /etc/hosts block (or the unmanaged line) to resolve this.")
                            .foregroundStyle(CD.textSecondary)
                        if HostsConflicts.hasBlocking(HostsConflicts.groupBlocking(conflicts, currentProfileId: profile.id)) {
                            Button("Resolve…", action: onResolveConflicts).buttonStyle(.cdSecondaryCompact)
                        }
                    }
                }
            }
        }
    }

    // MARK: node aliases

    private func nodeAliasesCard(_ dns: EndpointsDnsPresentation) -> some View {
        let aliasStatus = dns.zoneStatus(dns.aliasZone)
        return CDCollapsibleCard(id: "endpoints.nodeAliases") {
            Text("NODE HOST ALIASES (*.\(profile.id).\(nodeAliasDomain))")
                .font(CD.Typo.ui(CD.Typo.xs, weight: .semibold)).foregroundStyle(CD.textTertiary)
        } content: {
            VStack(spacing: 0) {
                ForEach(profile.hosts, id: \.name) { host in
                    let fqdn = "\(host.name).\(profile.id).\(nodeAliasDomain)"
                    hostRow {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(fqdn).font(CD.Typo.monoBody).foregroundStyle(CD.textPrimary).textSelection(.enabled)
                                CDTag("Node")
                            }
                            addressLine(host.address, port: host.port, status: dns.isLocalDns ? aliasStatus : nil)
                        }
                    } trailing: {
                        CDCopyButton(text: fqdn, title: "Copy \(fqdn)")
                        CDIconButton(title: "Open http://\(fqdn) in browser", systemImage: "arrow.up.right.square", size: 26) { onOpenUrl("http://\(fqdn)") }
                    }
                }
                if let bastion = profile.bastion {
                    let fqdn = "\(bastion.name).\(profile.id).\(nodeAliasDomain)"
                    hostRow {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(fqdn).font(CD.Typo.monoBody).foregroundStyle(CD.textPrimary).textSelection(.enabled)
                                CDTag("Bastion")
                            }
                            addressLine(bastion.address, port: bastion.port, status: dns.isLocalDns ? aliasStatus : nil)
                        }
                    } trailing: {
                        CDCopyButton(text: fqdn, title: "Copy bastion FQDN")
                    }
                }
            }
        }
    }

    private func addressLine(_ address: String, port: Int, status: EndpointsStatusLabel?) -> some View {
        var t = Text("Target IP: ") + Text(address).bold() + Text(" (port \(port))")
        if let status { t = t + Text(" · ") + Text(status.label).foregroundColor(color(status.tone)) }
        return t.font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
    }

    // MARK: discovered endpoints

    private func discoveredCard(_ dns: EndpointsDnsPresentation) -> some View {
        CDCollapsibleCard(id: "endpoints.discovered", onToggle: { model.handleCardToggle(open: $0) }) {
            Text("DISCOVERED INGRESS / GATEWAY ENDPOINTS (\(endpoints.count))")
                .font(CD.Typo.ui(CD.Typo.xs, weight: .semibold)).foregroundStyle(CD.textTertiary)
        } content: {
            if endpoints.isEmpty {
                CDEmptyState(systemImage: "point.3.connected.trianglepath.dotted", title: "No endpoints scanned yet",
                             description: "Scan the cluster for Ingress, APISIX, and Gateway API services to map them.") {
                    Button("Scan endpoints", action: onScan).buttonStyle(.cdSecondaryCompact).disabled(discoveringEndpoints)
                }
            } else {
                VStack(spacing: 0) {
                    ForEach(endpoints, id: \.resolvedId) { ep in endpointRow(ep, dns) }
                }
            }
        }
    }

    private func endpointRow(_ ep: DiscoveredEndpoint, _ dns: EndpointsDnsPresentation) -> some View {
        let endpointId = ep.resolvedId
        let option = model.optionsById[endpointId]
        let isRevealed = model.revealed?.endpointId == endpointId
        let errorMsg = model.errorByEndpoint?.endpointId == endpointId ? model.errorByEndpoint?.message : nil
        return hostRow {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(ep.host).font(CD.Typo.monoBody).foregroundStyle(CD.textPrimary).textSelection(.enabled)
                    CDTag(ep.source)
                }
                let base = Text("Target IP: ") + Text(ep.ip).bold() + Text(" · Resource: \(ep.resourceName)")
                if dns.isLocalDns {
                    let status = dns.endpointStatus(host: ep.host)
                    (base + Text(" · ") + Text(status.label).foregroundColor(color(status.tone)))
                        .font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                } else {
                    base.font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                }
                if isRevealed || errorMsg != nil {
                    EndpointLoginPanel(
                        revealed: isRevealed ? model.revealed : nil,
                        errorMessage: errorMsg,
                        visibleKeys: model.visibleKeys,
                        copiedKey: model.copiedKey,
                        clipboardNote: model.clipboardNote,
                        onToggleVisible: { model.toggleVisible($0) },
                        onCopy: { value, key in Task { await model.copyCredential(value, key: key) } },
                        onClose: { model.clearRevealedState() })
                }
            }
        } trailing: {
            ForEach(dns.approvableZones(forHost: ep.host, suggested: model.suggestedZones), id: \.self) { zone in approveButton(zone) }
            if let option {
                EndpointLoginButton(
                    option: option,
                    permission: model.permissionsById[endpointId] ?? .unknown,
                    loading: model.loadingEndpointId == endpointId,
                    isRevealed: isRevealed,
                    onClick: { Task { await model.reveal(option) } })
            }
            CDCopyButton(text: ep.host, title: "Copy \(ep.host)")
            CDIconButton(title: "Open https://\(ep.host) in browser", systemImage: "arrow.up.right.square", size: 26) { onOpenUrl("https://\(ep.host)") }
        }
    }

    // MARK: pieces

    private func approveButton(_ zone: String) -> some View {
        Button { onApproveZone(zone) } label: {
            CDBusyLabel(title: "Approve \(zone)", systemImage: nil, busy: approvingZone == zone)
        }
        .buttonStyle(.cdSecondaryCompact)
        .disabled(approvingZone != nil)
        .help("Serve everything under \(zone) from local DNS (requires admin approval)")
    }

    private func color(_ tone: EndpointsTone) -> Color {
        switch tone { case .success: CD.success; case .warning: CD.warning; case .tertiary: CD.textTertiary }
    }

    private func hostRow<Leading: View, Trailing: View>(
        @ViewBuilder _ leading: () -> Leading, @ViewBuilder trailing: () -> Trailing
    ) -> some View {
        HStack(alignment: .top, spacing: CD.Space.s3) {
            leading().frame(maxWidth: .infinity, alignment: .leading)
            HStack(spacing: 6) { trailing() }
        }
        .padding(.vertical, 6)
        .overlay(alignment: .bottom) { Rectangle().fill(CD.border).frame(height: 1) }
    }

    private func banner<Body: View>(title: String, @ViewBuilder _ body: () -> Body) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).fontWeight(.semibold)
            body()
        }
        .font(CD.Typo.caption).foregroundStyle(CD.textPrimary)
        .padding(CD.Space.s2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(CD.warningSoft, in: RoundedRectangle(cornerRadius: CD.Radius.md))
        .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.warningBorder, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }
}

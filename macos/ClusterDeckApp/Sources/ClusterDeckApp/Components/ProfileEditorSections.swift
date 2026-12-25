import SwiftUI

// Section builders for ProfileEditor (kept separate so ProfileEditor.swift stays readable).

/// Identity, host list and local-VM detection.
struct ProfileEditorHostsSection: View {
    @Bindable var model: ProfileEditorModel
    @Environment(\.api) private var api

    var body: some View {
        Section {
            if let err = model.detectError { ProfileEditorErrorText(text: err) }
            if let info = model.detectInfo {
                Text(info).font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            }
            if let detected = model.detectedHosts { detectedBox(detected) }
            if model.draft.hosts.isEmpty {
                Text("No hosts added yet. Use “Add host” to configure target machines.")
                    .font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
            }
            ForEach(Array(model.draft.hosts.enumerated()), id: \.element.id) { index, host in
                hostRow(index: index, id: host.id)
            }
        } header: {
            HStack(spacing: CD.Space.s2) {
                Text("Hosts (\(model.draft.hosts.count)) *").accessibilityAddTraits(.isHeader)
                Spacer()
                Button { Task { await model.detectLocal(api: api) } } label: {
                    CDBusyLabel(title: model.detectingLocal ? "Detecting…" : "Detect local VM", systemImage: "magnifyingglass", busy: model.detectingLocal)
                }
                .buttonStyle(.cdSecondaryCompact).disabled(model.detectingLocal)
                .help("Detect local VMs (Colima, Lima, Vagrant)")
                Button { model.addHost() } label: { Label("Add host", systemImage: "plus") }
                    .buttonStyle(.cdSecondaryCompact)
            }
        }
    }

    private func hostRow(index: Int, id: UUID) -> some View {
        let binding = { (kp: WritableKeyPath<ProfileEditorHostDraft, String>) in
            Binding<String>(
                get: { model.draft.hosts.first(where: { $0.id == id })?[keyPath: kp] ?? "" },
                set: { v in if let i = model.draft.hosts.firstIndex(where: { $0.id == id }) { model.draft.hosts[i][keyPath: kp] = v } })
        }
        let nameBinding = Binding<String>(
            get: { model.draft.hosts.first(where: { $0.id == id })?.name ?? "" },
            set: { model.renameHost(id: id, to: $0) })
        let authBinding = Binding<AuthMode>(
            get: { model.draft.hosts.first(where: { $0.id == id })?.auth ?? .key },
            set: { v in if let i = model.draft.hosts.firstIndex(where: { $0.id == id }) { model.draft.hosts[i].auth = v } })
        let n = index + 1
        return VStack(alignment: .leading, spacing: CD.Space.s2) {
            HStack {
                Text("Host #\(n)").font(CD.Typo.ui(CD.Typo.sm, weight: .semibold)).foregroundStyle(CD.textSecondary)
                Spacer()
                CDIconButton(title: "Remove host #\(n)", systemImage: "trash", danger: true, size: 24) { model.removeHost(id: id) }
            }
            TextField("Name *", text: nameBinding, prompt: Text("cka-m1"))
                .font(CD.Typo.monoBody).accessibilityLabel("Host #\(n) name")
            TextField("Address *", text: binding(\.address), prompt: Text("192.0.2.10"))
                .font(CD.Typo.monoBody).autocorrectionDisabled().accessibilityLabel("Host #\(n) address")
            HStack {
                TextField("Port", text: binding(\.port), prompt: Text("22"))
                    .font(CD.Typo.monoBody).accessibilityLabel("Host #\(n) port")
                TextField("User *", text: binding(\.user), prompt: Text("root"))
                    .font(CD.Typo.monoBody).autocorrectionDisabled().accessibilityLabel("Host #\(n) user")
            }
            TextField("Identity file", text: binding(\.identityFile), prompt: Text("~/.ssh/id_ed25519 (optional)"))
                .font(CD.Typo.monoBody).autocorrectionDisabled()
                .disabled(authBinding.wrappedValue == .password)
                .accessibilityLabel("Host #\(n) identity file")
            Picker("Auth", selection: authBinding) {
                Text("Key").tag(AuthMode.key)
                Text("Password").tag(AuthMode.password)
            }
            .help("SSH authentication mode for this host")
            .accessibilityLabel("Host #\(n) authentication mode")
        }
        .padding(.vertical, CD.Space.s1)
    }

    private func detectedBox(_ detected: [DiscoveredLocalHost]) -> some View {
        VStack(alignment: .leading, spacing: CD.Space.s2) {
            HStack {
                Text("Detected Local VMs (\(detected.count))").font(CD.Typo.ui(CD.Typo.sm, weight: .semibold))
                Spacer()
                CDIconButton(title: "Close detected VMs", systemImage: "xmark", size: 22) { model.detectedHosts = nil }
            }
            if detected.isEmpty {
                Text("No local VMs found (Colima, Lima, or Vagrant is not running or not installed).")
                    .font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
            }
            ForEach(model.groupedDetected) { group in
                VStack(alignment: .leading, spacing: CD.Space.s1) {
                    HStack {
                        Text(group.name).font(CD.Typo.ui(CD.Typo.sm, weight: .semibold)).foregroundStyle(CD.textSecondary)
                        Spacer()
                        if group.items.count > 1 {
                            Button("Apply all \(group.items.count) hosts") { model.applyAllFromGroup(group.items) }
                                .buttonStyle(.cdSecondaryCompact)
                        }
                    }
                    ForEach(Array(group.items.enumerated()), id: \.offset) { _, d in
                        HStack(alignment: .top) {
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: CD.Space.s2) {
                                    Text(d.hostName).font(CD.Typo.ui(CD.Typo.md, weight: .semibold))
                                    CDPill(d.status, variant: d.status == "Running" ? .success : .warning)
                                    if let rt = d.runtime { Text(rt).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textTertiary) }
                                }
                                Text(Self.meta(d)).font(CD.Typo.mono(CD.Typo.xs)).foregroundStyle(CD.textSecondary).textSelection(.enabled)
                            }
                            Spacer()
                            Button("Apply") { model.applyDetectedHost(d) }
                                .buttonStyle(.cdSecondaryCompact)
                                .accessibilityLabel("Apply detected host \(d.hostName)")
                        }
                    }
                }
            }
        }
        .padding(CD.Space.s3)
        .background(CD.bgSunken, in: RoundedRectangle(cornerRadius: CD.Radius.md))
    }

    static func meta(_ d: DiscoveredLocalHost) -> String {
        var s = "\(d.user)@\(d.address):\(d.port)"
        if let f = d.identityFile, !f.isEmpty { s += " · key: \(f.split(separator: "/").last.map(String.init) ?? f)" }
        if let k = d.kubeContext, !k.isEmpty { s += " · k8s: \(k)" }
        return s
    }
}

struct ProfileEditorErrorText: View {
    var text: String
    var body: some View {
        Text(text).font(CD.Typo.caption).foregroundStyle(CD.danger)
            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            .accessibilityLabel("Error: \(text)")
    }
}

struct ProfileEditorBastionSection: View {
    @Bindable var model: ProfileEditorModel
    var body: some View {
        Section {
            Toggle("Use a bastion host", isOn: Binding(get: { model.draft.useBastion }, set: { model.setUseBastion($0) }))
            if model.draft.useBastion {
                TextField("Name *", text: $model.draft.bastion.name, prompt: Text("bastion")).font(CD.Typo.monoBody)
                TextField("Address *", text: $model.draft.bastion.address, prompt: Text("192.0.2.1")).font(CD.Typo.monoBody).autocorrectionDisabled()
                HStack {
                    TextField("Port", text: $model.draft.bastion.port, prompt: Text("22")).font(CD.Typo.monoBody)
                    TextField("User *", text: $model.draft.bastion.user, prompt: Text("root")).font(CD.Typo.monoBody).autocorrectionDisabled()
                }
                TextField("Identity file", text: $model.draft.bastion.identityFile, prompt: Text("~/.ssh/id_ed25519 (optional)"))
                    .font(CD.Typo.monoBody).autocorrectionDisabled()
            }
        } header: { Text("Bastion").accessibilityAddTraits(.isHeader) }
    }
}

struct ProfileEditorBootstrapSection: View {
    @Bindable var model: ProfileEditorModel
    var body: some View {
        Section {
            Toggle("Enable password bootstrap", isOn: $model.draft.useBootstrap)
            if model.draft.useBootstrap {
                HStack {
                    TextField("Retries", text: $model.draft.bootstrapRetries).font(CD.Typo.monoBody)
                    TextField("Retry delay (seconds)", text: $model.draft.bootstrapRetryDelay).font(CD.Typo.monoBody)
                }
            }
        } header: { Text("Bootstrap").accessibilityAddTraits(.isHeader) }
    }
}

struct ProfileEditorKubeconfigSection: View {
    @Bindable var model: ProfileEditorModel
    @Environment(\.api) private var api

    var body: some View {
        Section {
            Toggle("Fetch kubeconfig from this profile", isOn: Binding(get: { model.draft.useKubeconfig }, set: { model.setUseKubeconfig($0) }))
            if model.draft.useKubeconfig {
                if let rt = model.draft.localRuntime {
                    Text("This profile's SSH address and port are re-detected from \(rt.provider.detectionSource) before each connection, so they stay correct after a VM restart.")
                        .font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
                }
                TextField("Remote path *", text: $model.draft.kubeRemotePath, prompt: Text("/etc/kubernetes/admin.conf"))
                    .font(CD.Typo.monoBody).autocorrectionDisabled()
                Picker("Control plane host *", selection: $model.draft.kubeControlPlane) {
                    Text("Select control plane host…").tag("")
                    // Keep a stale value selectable so the picker never shows an invalid selection.
                    if !model.draft.kubeControlPlane.isEmpty && !model.draft.hosts.contains(where: { $0.name == model.draft.kubeControlPlane }) {
                        Text(model.draft.kubeControlPlane).tag(model.draft.kubeControlPlane)
                    }
                    ForEach(Array(model.draft.hosts.enumerated()), id: \.element.id) { i, h in
                        Text(h.name.isEmpty ? "Host #\(i + 1)" : h.name).tag(h.name)
                    }
                }
                LabeledContent("Local kubeconfig path") {
                    Text(model.computedLocalKubePath).font(CD.Typo.monoBody).foregroundStyle(CD.textTertiary).textSelection(.enabled)
                }
                .help("Auto-managed")
                TextField("Context name *", text: $model.draft.kubeContext, prompt: Text("e.g. cka-lab"))
                    .font(CD.Typo.monoBody).autocorrectionDisabled()

                HStack {
                    Text("Import from local kubeconfig").font(CD.Typo.caption).foregroundStyle(CD.textSecondary)
                    Spacer()
                    Button { Task { await model.loadLocalContexts(api: api) } } label: {
                        CDBusyLabel(title: model.loadingContexts ? "Loading…" : "Load contexts", systemImage: "square.and.arrow.down", busy: model.loadingContexts)
                    }
                    .buttonStyle(.cdSecondaryCompact).disabled(model.loadingContexts)
                }
                if let e = model.contextLoadError { ProfileEditorErrorText(text: e) }
                if let ctxs = model.localKubeContexts {
                    Picker("Fill context name from", selection: Binding(get: { "" }, set: { if !$0.isEmpty { model.draft.kubeContext = $0 } })) {
                        Text(ctxs.isEmpty ? "No contexts found in local ~/.kube/config" : "Select a context…").tag("")
                        ForEach(ctxs, id: \.contextName) { Text("\($0.contextName) (\($0.server))").tag($0.contextName) }
                    }
                }
            }
        } header: { Text("Kubeconfig").accessibilityAddTraits(.isHeader) }
    }
}

struct ProfileEditorNetworkSection: View {
    @Bindable var model: ProfileEditorModel
    let approvedZones: [String]

    var body: some View {
        Section {
            Picker("Host name mapping", selection: $model.draft.hostMapping) {
                Text("Off").tag(HostMapping.off)
                Text("Manage /etc/hosts file entries").tag(HostMapping.hosts)
                Text("Local DNS (zones approved separately)").tag(HostMapping.localDns)
            }
            Text("Automatically maps profile host aliases in /etc/hosts bracketed by ClusterDeck BEGIN/END markers, or serves them through ClusterDeck's local DNS for zones you approve separately.")
                .font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
            if model.draft.hostMapping == .localDns && !approvedZones.isEmpty {
                LabeledContent("Approved zones") {
                    Text(approvedZones.joined(separator: ", ")).font(CD.Typo.monoBody).foregroundStyle(CD.textSecondary).textSelection(.enabled)
                }
            }
            TextField("Gateway public address (optional)", text: $model.draft.gatewayAddress, prompt: Text("203.0.113.10"))
                .font(CD.Typo.monoBody).autocorrectionDisabled()
            Text("Applies to the endpoint list and, when /etc/hosts management is on, to the hosts entries (independent of that setting). IP that discovered ingress/gateway endpoints map to, for example a cloud load balancer in front of private nodes. Leave empty to use the cluster's own load balancer or control-plane address.")
                .font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
        } header: { Text("Networking").accessibilityAddTraits(.isHeader) }
    }
}

struct ProfileEditorSsoSection: View {
    @Bindable var model: ProfileEditorModel
    var body: some View {
        Section {
            TextField("SSO username template (optional)", text: $model.draft.ssoUsernameTemplate, prompt: Text("{key}"))
                .font(CD.Typo.monoBody).autocorrectionDisabled()
            Text("How Keycloak realm usernames are derived from the keys of the keycloak-user-passwords Secret in Reveal login. Must contain {key} once; letters, digits and . _ @ - only. Leave empty for {key} (username = key). Example: beluga-{key} when the realm federates users under a prefix.")
                .font(CD.Typo.caption).foregroundStyle(CD.textTertiary)
        } header: { Text("Single sign-on").accessibilityAddTraits(.isHeader) }
    }
}

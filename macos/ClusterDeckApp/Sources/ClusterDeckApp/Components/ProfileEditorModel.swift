import Foundation
import Observation

// Form state for the profile editor (port of the state/handlers in src/components/ProfileEditor.tsx).
// The Rust core stays the enforcement point: the checks here only give fast feedback, and any error
// the core returns is surfaced verbatim. No credentials are ever part of a profile.

/// One editable host row. `id` is only for list identity and is ignored by equality (dirty tracking).
struct ProfileEditorHostDraft: Identifiable, Hashable, Sendable {
    var id = UUID()
    var name = ""
    var address = ""
    var port = "22"
    var user = "root"
    var identityFile = ""
    var auth: AuthMode = .key

    static func == (a: Self, b: Self) -> Bool {
        a.name == b.name && a.address == b.address && a.port == b.port && a.user == b.user
            && a.identityFile == b.identityFile && a.auth == b.auth
    }
    func hash(into h: inout Hasher) { h.combine(name); h.combine(address); h.combine(port); h.combine(user) }

    init(name: String = "", address: String = "", port: String = "22", user: String = "root",
         identityFile: String = "", auth: AuthMode = .key) {
        self.name = name; self.address = address; self.port = port; self.user = user
        self.identityFile = identityFile; self.auth = auth
    }

    init(_ h: Host) {
        self.init(name: h.name, address: h.address, port: String(h.port), user: h.user,
                  identityFile: h.identityFile ?? "", auth: h.auth)
    }
}

/// Every user-editable field; compared against the initial draft to compute `isDirty`.
struct ProfileEditorDraft: Hashable, Sendable {
    var id = ""
    var name = ""
    var hosts: [ProfileEditorHostDraft] = []
    var useBastion = false
    var bastion = ProfileEditorHostDraft(name: "bastion", address: "", port: "22", user: "root")
    var useBootstrap = false
    var bootstrapRetries = "3"
    var bootstrapRetryDelay = "5"
    var useKubeconfig = false
    var kubeRemotePath = "/etc/kubernetes/admin.conf"
    var kubeControlPlane = ""
    var kubeContext = ""
    var hostMapping: HostMapping = .off
    var gatewayAddress = ""
    var ssoUsernameTemplate = ""
    var localRuntime: LocalRuntimeSource?
}

/// A group of detected local VMs (one Colima/Lima/Vagrant project).
struct ProfileEditorDetectedGroup: Identifiable, Hashable, Sendable {
    var name: String
    var items: [DiscoveredLocalHost]
    var id: String { name + "\u{0}" + (items.first?.vagrantProjectDir ?? "") }
}

@MainActor @Observable
final class ProfileEditorModel {
    let initial: Profile?
    let isEditing: Bool
    var draft: ProfileEditorDraft
    private(set) var initialDraft: ProfileEditorDraft

    var localKubeContexts: [LocalKubeContext]?
    var loadingContexts = false
    var contextLoadError: String?

    var detectedHosts: [DiscoveredLocalHost]?
    var detectingLocal = false
    var detectError: String?
    var detectInfo: String?

    var saving = false
    var saveError: String?
    private(set) var baseFingerprint: String?

    init(initial: Profile?) {
        self.initial = initial
        isEditing = initial != nil
        var d = ProfileEditorDraft()
        if let p = initial {
            d.id = p.id
            d.name = p.name
            d.hosts = p.hosts.map(ProfileEditorHostDraft.init)
            if let b = p.bastion {
                d.useBastion = true
                d.bastion = ProfileEditorHostDraft(name: b.name, address: b.address, port: String(b.port),
                                                   user: b.user, identityFile: b.identityFile ?? "")
            }
            d.useBootstrap = p.bootstrap.enabled
            d.bootstrapRetries = String(p.bootstrap.retries)
            d.bootstrapRetryDelay = String(p.bootstrap.retryDelaySecs)
            d.useKubeconfig = p.kubeconfig != nil
            d.kubeRemotePath = p.kubeconfig?.remotePath ?? "/etc/kubernetes/admin.conf"
            d.kubeControlPlane = p.kubeconfig?.controlPlane ?? ""
            d.kubeContext = p.kubeconfig?.context ?? p.id
            d.hostMapping = p.hostMapping
            d.gatewayAddress = p.gatewayAddress ?? ""
            d.ssoUsernameTemplate = p.ssoUsernameTemplate ?? ""
            d.localRuntime = p.localRuntime
        }
        draft = d
        initialDraft = d
    }

    var isDirty: Bool { draft != initialDraft }

    /// `~/.clusterdeck/kubeconfigs/<id>.yaml` preview shown read-only.
    var computedLocalKubePath: String {
        let t = draft.id.trimmed
        return "~/.clusterdeck/kubeconfigs/\(t.isEmpty ? "<id>" : t).yaml"
    }

    // MARK: fingerprint (optimistic concurrency)

    func loadFingerprint(api: ClusterDeckAPI) async {
        guard let id = initial?.id else { return }
        if let fp = try? await api.getProfileFingerprint(id) { baseFingerprint = fp }
    }

    // MARK: host list

    func addHost() {
        let newName = "host-\(draft.hosts.count + 1)"
        draft.hosts.append(ProfileEditorHostDraft(name: newName))
        if draft.useKubeconfig && draft.kubeControlPlane.isEmpty { draft.kubeControlPlane = newName }
    }

    func renameHost(id: UUID, to newName: String) {
        guard let i = draft.hosts.firstIndex(where: { $0.id == id }) else { return }
        let old = draft.hosts[i].name
        draft.hosts[i].name = newName
        if draft.kubeControlPlane == old { draft.kubeControlPlane = newName }
    }

    func removeHost(id: UUID) {
        guard let i = draft.hosts.firstIndex(where: { $0.id == id }) else { return }
        let target = draft.hosts[i].name
        draft.hosts.remove(at: i)
        if !target.isEmpty && draft.kubeControlPlane == target {
            draft.kubeControlPlane = draft.hosts.first?.name ?? ""
        }
    }

    func setUseBastion(_ on: Bool) {
        draft.useBastion = on
        if on && draft.bastion.name.isEmpty {
            draft.bastion = ProfileEditorHostDraft(name: "bastion", address: "", port: "22", user: "root")
        }
    }

    func setUseKubeconfig(_ on: Bool) {
        draft.useKubeconfig = on
        if on && draft.kubeControlPlane.isEmpty, let first = draft.hosts.first { draft.kubeControlPlane = first.name }
        if on && draft.kubeContext.isEmpty && !draft.id.isEmpty { draft.kubeContext = draft.id }
    }

    // MARK: local VM detection (ADR-0005)

    static func deriveProjectName(_ d: DiscoveredLocalHost) -> String {
        d.instanceName.contains("/") ? String(d.instanceName.split(separator: "/", omittingEmptySubsequences: false)[0]) : d.instanceName
    }

    static func deriveBaseId(provider: String, projectName: String) -> String {
        let raw = "\(provider.lowercased())-\(projectName)"
        return String(raw.map { c in
            (c.isASCII && (c.isLowercase || c.isNumber)) || c == "_" || c == "-" ? c : "-"
        })
    }

    static func deriveFormattedName(provider: String, projectName: String) -> String { "\(projectName) (\(provider))" }

    static func localRuntimeSource(_ h: DiscoveredLocalHost) -> LocalRuntimeSource? {
        switch h.provider {
        case "Colima": LocalRuntimeSource(provider: .colima, instance: h.instanceName)
        case "Lima": LocalRuntimeSource(provider: .lima, instance: h.instanceName)
        case "Vagrant": h.vagrantProjectDir.map { LocalRuntimeSource(provider: .vagrant, instance: $0) }
        default: nil
        }
    }

    static func editorHost(_ d: DiscoveredLocalHost) -> ProfileEditorHostDraft {
        let volatile = d.volatileForward ?? false
        return ProfileEditorHostDraft(name: d.hostName, address: volatile ? "" : d.address,
                                      port: String(volatile ? 22 : d.port), user: d.user,
                                      identityFile: d.identityFile ?? "", auth: .key)
    }

    static func volatileForwardMessage(_ names: [String]) -> String {
        let target = names.count == 1 ? "VM \"\(names[0])\"" : "VMs (\(names.joined(separator: ", ")))"
        return "The private IP for \(target) could not be determined (only a volatile 127.0.0.1 forwarded port was found). Start the VM / add a private_network, or use Infrastructure → Set up cluster, or type the IP manually."
    }

    private static func isStopped(_ d: DiscoveredLocalHost) -> Bool {
        d.status.caseInsensitiveCompare("Stopped") == .orderedSame
    }

    /// A volatile forward carries no usable endpoint, so a saved host of the same name keeps its own,
    /// but only when the profile was unbound or bound to the detected runtime (another project's
    /// machine names collide). A stopped VM also keeps the saved identity (detection only has Vagrant's
    /// shared insecure key); a running one takes the detected identity. Nil when there is nothing to keep.
    private static func keptHost(_ d: DiscoveredLocalHost, in hosts: [ProfileEditorHostDraft],
                                 previousSource: LocalRuntimeSource?) -> ProfileEditorHostDraft? {
        guard d.volatileForward ?? false,
              previousSource == nil || previousSource == localRuntimeSource(d),
              var kept = hosts.first(where: { $0.name == d.hostName && !$0.address.trimmed.isEmpty })
        else { return nil }
        guard isStopped(d) else {
            var host = editorHost(d)
            host.address = kept.address
            host.port = kept.port
            return host
        }
        if kept.user.trimmed.isEmpty { kept.user = d.user }
        return kept
    }

    private func reportVolatile(missing: [String], kept: [DiscoveredLocalHost]) {
        detectError = missing.isEmpty ? nil : Self.volatileForwardMessage(missing)
        var info: [String] = []
        if kept.contains(where: Self.isStopped) {
            // An unbound profile is never re-resolved, so only promise that when it is bound.
            info.append(draft.localRuntime == nil
                ? "VM is stopped — kept the saved address."
                : "VM is stopped — kept the saved address; it will be re-resolved when the VM runs.")
        }
        if kept.contains(where: { !Self.isStopped($0) }) {
            info.append("Kept the saved address; the VM's private IP could not be detected.")
        }
        detectInfo = info.isEmpty ? nil : info.joined(separator: " ")
    }

    var groupedDetected: [ProfileEditorDetectedGroup] {
        var groups: [ProfileEditorDetectedGroup] = []
        for d in detectedHosts ?? [] {
            let key = d.instanceName.contains("/")
                ? "\(d.provider): \(Self.deriveProjectName(d))"
                : "\(d.provider) (\(d.instanceName))"
            // Two Vagrant projects with the same folder name stay separate groups.
            if let i = groups.firstIndex(where: {
                $0.name == key && $0.items.first?.vagrantProjectDir == d.vagrantProjectDir
            }) { groups[i].items.append(d) }
            else { groups.append(.init(name: key, items: [d])) }
        }
        return groups
    }

    func detectLocal(api: ClusterDeckAPI) async {
        detectingLocal = true
        detectError = nil
        detectInfo = nil
        defer { detectingLocal = false }
        do {
            let list = try await api.detectLocalHosts()
            detectedHosts = list
            if list.isEmpty { detectError = "No local VMs found (Colima or Lima is not running or not installed)." }
        } catch {
            detectError = Self.message(error)
        }
    }

    static func isControlPlaneName(_ name: String) -> Bool {
        // ASCII only, like Rust's `to_ascii_lowercase` / `is_ascii_digit`.
        let lower = String(String.UnicodeScalarView(name.unicodeScalars.map { c in
            ("A"..."Z").contains(c) ? Unicode.Scalar(UInt8(c.value) + 32) : c
        }))
        if lower.contains("master") || lower.contains("control") { return true }
        let words = lower.split { $0 == "-" || $0 == "_" }
            .map { String($0.reversed().drop(while: { $0.isASCII && $0.isNumber }).reversed()) }
            .filter { !$0.isEmpty }
        return words.contains("cp")
            || (words.contains("server") && words.allSatisfy { ["server", "k3s", "k8s", "rke", "kube"].contains($0) })
    }

    /// Kubeconfig is newly enabled only when detection found a file. An empty detection never turns
    /// an existing one off; a dangling control plane is remapped to a host that exists.
    private func applyKubeconfigIfPresent(_ source: DiscoveredLocalHost) {
        if let ctx = source.kubeContext, !ctx.isEmpty, let path = source.kubeRemotePath, !path.isEmpty {
            draft.useKubeconfig = true
            draft.kubeControlPlane = source.hostName
            draft.kubeContext = ctx
            draft.kubeRemotePath = path
        }
        guard draft.useKubeconfig, !draft.hosts.contains(where: { $0.name == draft.kubeControlPlane }) else { return }
        let fallback = draft.hosts.first { Self.isControlPlaneName($0.name) } ?? draft.hosts.first
        draft.kubeControlPlane = fallback?.name ?? ""
    }

    private func prefillIdentity(_ d: DiscoveredLocalHost) {
        let project = Self.deriveProjectName(d)
        if draft.id.trimmed.isEmpty { draft.id = Self.deriveBaseId(provider: d.provider, projectName: project) }
        if draft.name.trimmed.isEmpty { draft.name = Self.deriveFormattedName(provider: d.provider, projectName: project) }
    }

    func applyDetectedHost(_ detected: DiscoveredLocalHost) {
        let previousSource = draft.localRuntime
        draft.localRuntime = Self.localRuntimeSource(detected)
        prefillIdentity(detected)
        let volatile = detected.volatileForward ?? false
        let kept = Self.keptHost(detected, in: draft.hosts, previousSource: previousSource)
        let newHost = kept ?? Self.editorHost(detected)
        let hosts = draft.hosts
        if let i = hosts.firstIndex(where: {
            $0.name == detected.hostName
                || (!volatile && $0.address == detected.address && $0.port == String(detected.port))
        }) {
            if draft.kubeControlPlane == draft.hosts[i].name { draft.kubeControlPlane = newHost.name }
            draft.hosts[i] = newHost
        } else if hosts.count == 1 && (hosts[0].address.isEmpty || hosts[0].name.hasPrefix("host-")) {
            draft.hosts = [newHost]
        } else {
            draft.hosts.append(newHost)
        }
        // Hosts from two Vagrant projects share machine names, so one project must not re-resolve both.
        // A nil previous source means the other hosts were typed by hand: they are unbound too.
        if draft.hosts.count > 1, previousSource != draft.localRuntime,
           previousSource?.provider == .vagrant || draft.localRuntime?.provider == .vagrant {
            draft.localRuntime = nil
        }
        applyKubeconfigIfPresent(detected)
        reportVolatile(missing: volatile && kept == nil ? [detected.hostName] : [],
                       kept: kept == nil ? [] : [detected])
        detectedHosts = nil
    }

    func applyAllFromGroup(_ items: [DiscoveredLocalHost]) {
        guard let first = items.first else { return }
        // Bind the profile to a runtime only when every host comes from that same runtime.
        let source = Self.localRuntimeSource(first)
        let previousSource = draft.localRuntime
        draft.localRuntime = items.allSatisfy { Self.localRuntimeSource($0) == source } ? source : nil
        prefillIdentity(first)
        let saved = draft.hosts
        var kept: [DiscoveredLocalHost] = []
        var missing: [String] = []
        draft.hosts = items.map { item in
            if let host = Self.keptHost(item, in: saved, previousSource: previousSource) {
                kept.append(item)
                return host
            }
            if item.volatileForward ?? false { missing.append(item.hostName) }
            return Self.editorHost(item)
        }
        let master = items.first { !($0.kubeContext ?? "").isEmpty }
            ?? items.first { Self.isControlPlaneName($0.hostName) } ?? first
        applyKubeconfigIfPresent(master)
        reportVolatile(missing: missing, kept: kept)
        detectedHosts = nil
    }

    // MARK: local kubeconfig contexts

    func loadLocalContexts(api: ClusterDeckAPI) async {
        loadingContexts = true
        contextLoadError = nil
        defer { loadingContexts = false }
        do { localKubeContexts = try await api.listLocalKubeContexts() }
        catch { contextLoadError = Self.message(error) }
    }

    // MARK: validation + save

    static let profileIdPattern = "^[a-z0-9_-]+$"

    /// First failing rule, or nil. Mirrors the React form; the core re-validates on save.
    func validate() -> String? {
        let id = draft.id.trimmed
        if id.isEmpty { return "Profile ID is required." }
        if !isEditing && id.range(of: Self.profileIdPattern, options: .regularExpression) == nil {
            return "Profile ID must contain only lowercase letters, numbers, hyphens (-), and underscores (_)."
        }
        if draft.name.trimmed.isEmpty { return "Profile Name is required." }
        if draft.hosts.isEmpty { return "At least one host is required." }
        for (i, h) in draft.hosts.enumerated()
        where h.name.trimmed.isEmpty || h.address.trimmed.isEmpty || h.user.trimmed.isEmpty {
            return "Host #\(i + 1) must have a name, address, and user."
        }
        if draft.useBastion {
            let b = draft.bastion
            if b.name.trimmed.isEmpty || b.address.trimmed.isEmpty || b.user.trimmed.isEmpty {
                return "Bastion host must have a name, address, and user."
            }
        }
        if draft.useKubeconfig {
            if draft.kubeRemotePath.trimmed.isEmpty { return "Kubeconfig remote path is required." }
            if draft.kubeControlPlane.trimmed.isEmpty { return "Control plane host must be selected for kubeconfig." }
            if draft.kubeContext.trimmed.isEmpty { return "Kubeconfig context name is required." }
        }
        // Fast feedback for rules the core enforces (validate.rs): SSH identifiers, SSO template, gateway IP.
        for (i, h) in draft.hosts.enumerated() {
            for v in [h.name, h.address, h.user] where !Self.isSafeSshIdentifier(v.trimmed) {
                return "Host #\(i + 1) has an invalid value: \(v.trimmed)"
            }
        }
        if draft.useBastion {
            for v in [draft.bastion.name, draft.bastion.address, draft.bastion.user] where !Self.isSafeSshIdentifier(v.trimmed) {
                return "Bastion host has an invalid value: \(v.trimmed)"
            }
        }
        let sso = draft.ssoUsernameTemplate.trimmed
        if !sso.isEmpty && !Self.isSafeSsoTemplate(sso) {
            return "SSO username template must contain {key} exactly once; other characters may only be letters, digits and . _ @ - (max 64)."
        }
        let gw = draft.gatewayAddress.trimmed
        if !gw.isEmpty && !Self.isConcreteIP(gw) { return "Gateway public address must be a valid, non-unspecified IP address." }
        return nil
    }

    static func isSafeSshIdentifier(_ s: String) -> Bool {
        !s.isEmpty && !s.hasPrefix("-") && !s.contains("\n") && !s.contains("\r")
    }

    static func isSafeSsoTemplate(_ s: String) -> Bool {
        guard s.utf8.count <= 64, s.components(separatedBy: "{key}").count == 2 else { return false }
        let rest = s.replacingOccurrences(of: "{key}", with: "")
        return rest.utf8.allSatisfy { b in
            (b >= 48 && b <= 57) || (b >= 65 && b <= 90) || (b >= 97 && b <= 122) || b == 46 || b == 95 || b == 64 || b == 45
        }
    }

    static func isConcreteIP(_ s: String) -> Bool {
        var v4 = in_addr(), v6 = in6_addr()
        if inet_pton(AF_INET, s, &v4) == 1 { return v4.s_addr != 0 }
        if inet_pton(AF_INET6, s, &v6) == 1 {
            return !withUnsafeBytes(of: &v6) { $0.allSatisfy { $0 == 0 } }
        }
        return false
    }

    private static func port(_ s: String, fallback: Int = 22) -> Int {
        let v = Int(s.trimmed) ?? 0
        return v == 0 ? fallback : v
    }

    private static func nilIfEmpty(_ s: String) -> String? { let t = s.trimmed; return t.isEmpty ? nil : t }

    /// Builds the profile to persist. Trusted CAs and approved DNS zones are carried over untouched.
    func buildProfile() -> Profile {
        let id = draft.id.trimmed
        return Profile(
            id: id,
            name: draft.name.trimmed,
            hosts: draft.hosts.map {
                Host(name: $0.name.trimmed, address: $0.address.trimmed, port: Self.port($0.port),
                     user: $0.user.trimmed, identityFile: Self.nilIfEmpty($0.identityFile), auth: $0.auth)
            },
            bastion: draft.useBastion ? Bastion(
                name: draft.bastion.name.trimmed, address: draft.bastion.address.trimmed,
                port: Self.port(draft.bastion.port), user: draft.bastion.user.trimmed,
                identityFile: Self.nilIfEmpty(draft.bastion.identityFile)) : nil,
            bootstrap: BootstrapPolicy(enabled: draft.useBootstrap, retries: Self.port(draft.bootstrapRetries, fallback: 3),
                                       retryDelaySecs: Self.port(draft.bootstrapRetryDelay, fallback: 5)),
            kubeconfig: draft.useKubeconfig ? KubeconfigSource(
                remotePath: draft.kubeRemotePath.trimmed, controlPlane: draft.kubeControlPlane.trimmed,
                localPath: "~/.clusterdeck/kubeconfigs/\(id).yaml", context: draft.kubeContext.trimmed) : nil,
            hostMapping: draft.hostMapping,
            approvedDnsZones: initial?.approvedDnsZones ?? [],
            gatewayAddress: Self.nilIfEmpty(draft.gatewayAddress),
            ssoUsernameTemplate: Self.nilIfEmpty(draft.ssoUsernameTemplate),
            trustedCas: initial?.trustedCas ?? [],
            localRuntime: draft.localRuntime)
    }

    /// Banner content for the DNS result of a save (nil when there is nothing to report).
    static func dnsStatus(_ view: DnsApplyView?) -> StatusMessageContent? {
        guard let view else { return nil }
        if view.cancelled {
            return .init(type: .warning, title: "Profile Saved (DNS Incomplete)",
                         details: ["Admin approval was cancelled; local DNS was not updated."])
        }
        if !view.conflicts.isEmpty {
            return .init(type: .warning, title: "Profile Saved with DNS Conflicts",
                         details: ["Local DNS updated with conflicts: \(view.conflicts.map(\.zone).joined(separator: ", "))"])
        }
        return nil
    }

    /// Validates and saves. Returns the saved profile on success; on failure sets `saveError` (the core's
    /// message verbatim, including the "changed elsewhere" conflict) and returns nil.
    func save(api: ClusterDeckAPI, status: StatusStore?) async -> Profile? {
        guard !saving else { return nil }
        if let problem = validate() { saveError = problem; return nil }
        let profile = buildProfile()
        saving = true
        saveError = nil
        defer { saving = false }
        do {
            let view = try await api.saveProfile(profile, baseFingerprint)
            if let s = Self.dnsStatus(view) { status?.pushStatus(s) }
            initialDraft = draft
            return profile
        } catch {
            saveError = Self.message(error)
            return nil
        }
    }

    static func message(_ error: Error) -> String { (error as? APIError)?.message ?? error.localizedDescription }
}

extension String {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

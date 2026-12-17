import SwiftUI

/// Port of `PermissionState` in EndpointLoginControls.tsx.
enum PermissionState: Sendable, Hashable { case checking, permitted, forbidden, unknown }

extension DiscoveredEndpoint {
    /// Port of `getEndpointId`: the core's id when present, else `<source>:<resource_name>:<host>`.
    var resolvedId: String {
        if let id, !id.isEmpty { return id }
        return "\(source):\(resourceName):\(host)"
    }
}

/// Tooltip of the reveal button (same copy as the React `title`).
enum EndpointLoginCopy {
    static func revealHelp(_ option: EndpointLoginOption) -> String {
        var s = "Read login from \(option.namespace)/\(option.secretName)"
        if let sso = option.sso {
            s += " and the Keycloak realm users (signs in via Keycloak\(sso.realm.map { ", realm \($0)" } ?? ""))"
        }
        s += " (auto-clears after 60s)"
        if option.routeNamespace != option.namespace {
            s += " — cross-namespace route \(option.routeResource): whoever controls namespace \(option.routeNamespace) controls this route"
        }
        return s
    }
}

struct EndpointLoginButton: View {
    var option: EndpointLoginOption
    var permission: PermissionState
    var loading: Bool
    var isRevealed: Bool
    var onClick: () -> Void

    var body: some View {
        if permission == .forbidden {
            Button {} label: {
                Label("Not permitted (\(option.serviceName))", systemImage: "key.fill")
            }
            .buttonStyle(.cdSecondaryCompact)
            .disabled(true)
            .help("Your credentials for this cluster cannot read \(option.namespace)/\(option.secretName)")
        } else {
            let title = isRevealed ? "Hide login (\(option.serviceName))" : "Reveal login (\(option.serviceName))"
            Button(action: onClick) {
                CDBusyLabel(title: title, systemImage: "key.fill", busy: loading)
            }
            .buttonStyle(.cdSecondaryCompact)
            .disabled(loading || permission != .permitted)
            .help(EndpointLoginCopy.revealHelp(option))
            .accessibilityLabel(title)
        }
    }
}

struct EndpointLoginPanel: View {
    var revealed: RevealedEndpointLogin?
    var errorMessage: String?
    var visibleKeys: Set<String>
    var copiedKey: String?
    var clipboardNote: String?
    var onToggleVisible: (String) -> Void
    var onCopy: (_ value: String, _ key: String?) -> Void
    var onClose: () -> Void

    private static let mask = "••••••••••••"

    var body: some View {
        if let errorMessage {
            Text(errorMessage)
                .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.warning)
                .frame(maxWidth: .infinity, alignment: .leading)
                .panelChrome()
                .accessibilityLabel("Login error: \(errorMessage)")
        } else if let revealed {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: CD.Space.s2) {
                    (Text("Service ") + mono("\(revealed.namespace)/\(revealed.serviceName)") + Text(" · Auto-clears in 60s"))
                        .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textSecondary)
                    Spacer()
                    Button("Close", action: onClose).buttonStyle(.cdSecondaryCompact)
                }
                ForEach(Array(revealed.groups.enumerated()), id: \.offset) { gi, group in
                    groupView(gi, group, serviceName: revealed.serviceName)
                }
                if revealed.routeNamespace != revealed.namespace {
                    (Text("Cross-namespace route: ") + mono(revealed.routeResource) + Text(" (host ") + mono(revealed.host)
                        + Text(") forwards to Service ") + mono("\(revealed.namespace)/\(revealed.serviceName)")
                        + Text(". Whoever controls namespace ") + mono(revealed.routeNamespace)
                        + Text(" controls this route — only sign in if you trust it."))
                        .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.warning)
                        .accessibilityLabel("Warning: cross-namespace route. Whoever controls namespace \(revealed.routeNamespace) controls this route; only sign in if you trust it.")
                }
                if let clipboardNote {
                    Text(clipboardNote).font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                }
            }
            .panelChrome()
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Service login for \(revealed.serviceName)")
        }
    }

    private func mono(_ s: String) -> Text { Text(s).font(CD.Typo.mono(CD.Typo.xs)) }

    @ViewBuilder
    private func groupView(_ gi: Int, _ group: LoginGroup, serviceName: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 0) {
                Text(group.label)
                if !group.namespace.isEmpty {
                    Text(" · Secret ")
                    Text("\(group.namespace)/\(group.secretName)").font(CD.Typo.mono(CD.Typo.xs))
                }
            }
            .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textSecondary)
            if let code = group.error {
                Text(LoginMessages.loginError(
                    code: code.rawValue,
                    secretRef: "\(group.namespace.isEmpty ? "keycloak" : group.namespace)/\(group.secretName)",
                    serviceName: serviceName))
                    .font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.warning)
            }
            ForEach(Array(group.accounts.enumerated()), id: \.offset) { ai, account in
                accountRow(key: "\(gi):\(ai)", account: account)
            }
        }
    }

    @ViewBuilder
    private func accountRow(key: String, account: LoginAccount) -> some View {
        let visible = visibleKeys.contains(key)
        HStack(spacing: CD.Space.s3) {
            HStack(spacing: 6) {
                Text("Username:").foregroundStyle(CD.textSecondary)
                if let username = account.username {
                    Text(username).font(CD.Typo.monoBody).foregroundStyle(CD.textPrimary).textSelection(.enabled)
                    if let k = account.key, k != username {
                        Text("key: \(k)").font(CD.Typo.ui(CD.Typo.xs)).foregroundStyle(CD.textTertiary)
                    }
                    CDIconButton(title: "Copy username \(username)", systemImage: "doc.on.doc", size: 24) { onCopy(username, nil) }
                } else {
                    Text("Not set in secret").foregroundStyle(CD.textTertiary)
                }
            }
            HStack(spacing: 6) {
                Text("Password:").foregroundStyle(CD.textSecondary)
                // Never put the value in an accessibility label; sighted users see it only after Reveal.
                Text(visible ? account.password : Self.mask)
                    .font(CD.Typo.monoBody).foregroundStyle(CD.textPrimary)
                    .privacySensitive()
                    .accessibilityLabel(visible ? "Password shown on screen" : "Password hidden")
                Button { onToggleVisible(key) } label: {
                    Label(visible ? "Hide" : "Reveal", systemImage: visible ? "eye.slash" : "eye")
                }
                .buttonStyle(.cdSecondaryCompact)
                .help(visible ? "Hide password" : "Reveal password")
                .accessibilityLabel(visible ? "Hide password" : "Reveal password")
                Button { onCopy(account.password, key) } label: {
                    Label(copiedKey == key ? "Copied" : "Copy", systemImage: copiedKey == key ? "checkmark" : "doc.on.doc")
                }
                .buttonStyle(.cdSecondaryCompact)
                .help("Copy password to clipboard")
                .accessibilityLabel(copiedKey == key ? "Password copied" : "Copy password to clipboard")
            }
            Spacer(minLength: 0)
        }
        .font(CD.Typo.caption)
    }
}

private extension View {
    func panelChrome() -> some View {
        self.padding(.horizontal, 10).padding(.vertical, CD.Space.s2)
            .background(CD.bgElevated, in: RoundedRectangle(cornerRadius: CD.Radius.md))
            .overlay(RoundedRectangle(cornerRadius: CD.Radius.md).stroke(CD.border, lineWidth: 1))
            .padding(.top, CD.Space.s2)
    }
}

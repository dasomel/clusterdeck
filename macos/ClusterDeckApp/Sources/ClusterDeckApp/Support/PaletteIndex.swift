import Foundation

/// Everything a palette row or a cockpit button can do. There is deliberately no service-login case:
/// login is reachable only from the Endpoints tab (ADR-0014).
enum PaletteAction: Hashable, Sendable {
    case goTo(AppSection)
    case openCluster(String)
    case connect(String)
    case test(String)
    case diagnose(String)
    case openSsh(String, host: String)
    case openUrl(String, url: String)
    case copyContext(String)
    case copyKubectl(String)
    case newCluster
    case refresh
}

/// Which quick actions a cluster offers right now; shared by the palette and the menu-bar cockpit.
struct ClusterAvailability: Hashable, Sendable {
    var route: ConnectRoute
    var canConnect: Bool
    var canTest: Bool
    /// Test needs a typed SSH password first, so it goes through the main window.
    var testNeedsWindow: Bool
    var canDiagnose: Bool
    /// Control plane first: the default terminal target.
    var sshHosts: [String]
    /// The merged kubeconfig context is named after the profile id (kubeconfig normalization).
    var contextName: String?

    init(_ profile: Profile, busy: Bool) {
        let hasHosts = !profile.hosts.isEmpty
        route = ConnectRoute.of(profile)
        canConnect = hasHosts && !busy
        canTest = hasHosts && !busy
        testNeedsWindow = profile.hosts.contains { $0.auth == .password }
        canDiagnose = !busy
        let names = profile.hosts.map(\.name)
        if let main = profile.kubeconfig?.controlPlane, names.contains(main) {
            sshHosts = [main] + names.filter { $0 != main }
        } else {
            sshHosts = names
        }
        contextName = profile.kubeconfig == nil ? nil : profile.id
    }

    static func kubectlCommand(_ context: String) -> String { "kubectl --context \(context)" }
}

struct PaletteItem: Identifiable, Hashable, Sendable {
    enum Category: String, Sendable {
        case cluster = "Cluster", action = "Action", section = "Go to", app = "App"
    }

    var action: PaletteAction
    var title: String
    var subtitle: String?
    var keywords: String = ""
    var systemImage: String
    var category: Category
    /// Listed before anything is typed.
    var suggested = false

    var id: PaletteAction { action }
}

/// What the palette knows about a cluster beyond its profile.
struct PaletteClusterFacts: Sendable {
    var busy = false
    /// "Connect all failing" is running.
    var connectLocked = false
    var health = "not verified"
    var endpointHosts: [String] = []
}

/// The highlighted palette row, tracked by item id so that it survives the list changing underneath.
struct PaletteSelection: Hashable, Sendable {
    var id: PaletteItem.ID?

    /// Position of the selected item; the first one when it is gone. nil for an empty list.
    func index(in items: [PaletteItem]) -> Int? {
        items.isEmpty ? nil : items.firstIndex { $0.id == id } ?? 0
    }

    /// Pins the selection to a concrete item, keeping it when it is still listed.
    mutating func resolve(in items: [PaletteItem]) {
        id = index(in: items).map { items[$0].id }
    }

    mutating func move(_ delta: Int, in items: [PaletteItem]) {
        guard let current = index(in: items) else { return }
        id = items[(current + delta + items.count) % items.count].id
    }
}

/// Builds and ranks palette items. Pure: no stores, no side effects.
enum PaletteIndex {
    static func build(profiles: [Profile], facts: [String: PaletteClusterFacts] = [:], selectedId: String? = nil) -> [PaletteItem] {
        // The selected cluster leads, so an empty query already offers its actions.
        let ordered = profiles.filter { $0.id == selectedId } + profiles.filter { $0.id != selectedId }
        var actions: [PaletteItem] = []
        var clusters: [PaletteItem] = []
        for profile in ordered {
            let fact = facts[profile.id] ?? PaletteClusterFacts()
            clusters.append(PaletteItem(
                action: .openCluster(profile.id), title: profile.name,
                subtitle: "\(fact.busy ? "working…" : fact.health) · \(Format.count(profile.hosts.count, "host"))",
                keywords: "\(profile.id) cluster go open", systemImage: "network", category: .cluster, suggested: true))
            actions += clusterActions(profile, fact, selected: profile.id == selectedId)
        }
        let sections = AppSection.allCases.map {
            PaletteItem(action: .goTo($0), title: $0.label, subtitle: $0.shortcutHint, keywords: "go to screen section",
                        systemImage: $0.systemImage, category: .section, suggested: true)
        }
        let app = [
            PaletteItem(action: .newCluster, title: "New Cluster", subtitle: "⌘N", keywords: "add create profile",
                        systemImage: "plus", category: .app, suggested: true),
            PaletteItem(action: .refresh, title: "Refresh", subtitle: "⌘R", keywords: "reload status",
                        systemImage: "arrow.clockwise", category: .app, suggested: true),
        ]
        return actions.filter(\.suggested) + clusters + actions.filter { !$0.suggested } + sections + app
    }

    private static func clusterActions(_ p: Profile, _ fact: PaletteClusterFacts, selected: Bool) -> [PaletteItem] {
        let can = ClusterAvailability(p, busy: fact.busy)
        var out: [PaletteItem] = []
        func add(_ action: PaletteAction, _ verb: String, _ subtitle: String?, _ keywords: String, _ symbol: String,
                 suggested: Bool = false) {
            out.append(PaletteItem(action: action, title: "\(verb) \(p.name)", subtitle: subtitle,
                                   keywords: "\(p.id) \(keywords)", systemImage: symbol, category: .action,
                                   suggested: suggested && selected))
        }
        if can.canConnect && !fact.connectLocked {
            add(.connect(p.id), "Connect", can.route == .mainWindow ? "Asks for a password" : "Sync kubeconfig and endpoints",
                "sync retry", "bolt", suggested: true)
        }
        if can.canTest {
            add(.test(p.id), "Test connection to", can.testNeedsWindow ? "Asks for a password" : "Probe SSH reachability",
                "ping ssh probe", "antenna.radiowaves.left.and.right", suggested: true)
        }
        if can.canDiagnose {
            add(.diagnose(p.id), "Diagnose", "Connection Doctor", "doctor fix debug", "stethoscope", suggested: true)
        }
        for (index, host) in can.sshHosts.enumerated() {
            add(.openSsh(p.id, host: host), "Open SSH terminal on", host, "\(host) shell", "terminal",
                suggested: index == 0)
        }
        var seen = Set<String>()
        for host in fact.endpointHosts where seen.insert(host).inserted {
            add(.openUrl(p.id, url: "https://\(host)"), "Open \(host) from", "https://\(host)",
                "browser web endpoint url", "arrow.up.right.square")
        }
        if let context = can.contextName {
            add(.copyContext(p.id), "Copy context name of", context, "kubectl kubeconfig clipboard", "doc.on.doc")
            add(.copyKubectl(p.id), "Copy kubectl command for", ClusterAvailability.kubectlCommand(context),
                "context clipboard", "doc.on.clipboard")
        }
        return out
    }

    // MARK: ranking

    /// Empty query: the suggested items in build order. Otherwise every word must match somewhere and the
    /// best total score wins; ties keep build order.
    static func rank(_ query: String, _ items: [PaletteItem]) -> [PaletteItem] {
        let words = query.lowercased().split(separator: " ").map(String.init)
        if words.isEmpty { return items.filter(\.suggested) }
        return items.enumerated()
            .compactMap { offset, item -> (Int, Int, PaletteItem)? in
                score(words, item).map { ($0, offset, item) }
            }
            .sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
            .map(\.2)
    }

    static func score(_ words: [String], _ item: PaletteItem) -> Int? {
        let title = item.title.lowercased()
        let extra = "\(item.subtitle ?? "") \(item.keywords)".lowercased()
        var total = 0
        for word in words {
            if let s = score(word, in: title) {
                total += s
            } else if extra.contains(word) {
                total += 10
            } else {
                return nil
            }
        }
        // A cluster's own row beats its actions when only its name was typed.
        return total + (item.category == .cluster ? 5 : 0)
    }

    /// Prefix, then word start, then substring, then a subsequence that begins on a word start.
    static func score(_ word: String, in text: String) -> Int? {
        if text.hasPrefix(word) { return 100 }
        let chars = Array(text)
        let starts = chars.indices.filter { $0 == 0 || !(chars[$0 - 1].isLetter || chars[$0 - 1].isNumber) }
        if starts.contains(where: { String(chars[$0...]).hasPrefix(word) }) { return 80 }
        if text.contains(word) { return 50 }
        let wanted = Array(word)
        var best: Int?
        for start in starts where chars[start] == wanted[0] {
            var matched = 1
            var i = start + 1
            var last = start
            while matched < wanted.count && i < chars.count {
                if chars[i] == wanted[matched] { matched += 1; last = i }
                i += 1
            }
            guard matched == wanted.count else { continue }
            let gaps = last - start + 1 - wanted.count
            // Widely scattered letters are noise, not a match.
            guard gaps <= wanted.count * 3 else { continue }
            best = max(best ?? 0, max(11, 40 - gaps))
        }
        return best
    }
}

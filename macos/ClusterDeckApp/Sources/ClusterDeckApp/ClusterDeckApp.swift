import AppKit
import SwiftUI

/// Runs the core lifecycle: `startup()` at launch; `shutdown()` before the process exits so SSH tunnels
/// are stopped (ADR-0009). Termination is deferred until shutdown completes.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { await CoreLifecycle.startup() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task { @MainActor in
            await CoreLifecycle.shutdown()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct ClusterDeckMain: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var stores = AppStores()

    var body: some Scene {
        WindowGroup("ClusterDeck", id: "main") {
            MainWindow()
                .clusterDeckEnvironment(stores)
                .frame(minWidth: 960, minHeight: 620)
                .task {
                    await stores.profiles.reload()
                    await stores.inventory.refresh()
                    await stores.updates.checkSilently()
                }
        }
        .commands {
            CommandGroup(after: .appInfo) {
                Button(stores.updates.menuTitle) { Task { await stores.updates.checkInteractively() } }
            }
            CommandGroup(replacing: .newItem) {
                Button("New Cluster") {
                    stores.section.paletteOpen = false
                    stores.section.requestNewCluster()
                }
                    .keyboardShortcut("n", modifiers: .command)
                    .disabled(stores.section.section != .clusters)
            }
            CommandMenu("Go") {
                PaletteCommandButton(section: stores.section)
                Divider()
                ForEach(Array(AppSection.allCases.enumerated()), id: \.element) { idx, s in
                    Button(s.label) {
                        stores.section.paletteOpen = false
                        stores.section.setSection(s)
                    }
                        .keyboardShortcut(s == .settings ? KeyEquivalent(",") : KeyEquivalent(Character("\(idx + 1)")), modifiers: .command)
                }
                Divider()
                Button("Refresh") {
                    stores.section.paletteOpen = false
                    stores.status.clearStatus()
                    stores.section.requestRefresh()
                }
                .keyboardShortcut("r", modifiers: .command)
            }
        }

        MenuBarExtra {
            MenuBarView()
                .clusterDeckEnvironment(stores)
        } label: {
            MenuBarLabel(profiles: stores.profiles, sessions: stores.sessions)
        }
        .menuBarExtraStyle(.window)
    }
}

import Foundation
import ClusterDeckFFI

// The app binary doubles as the local-DNS responder (ADR-0011): the `com.clusterdeck.dns`
// LaunchAgent runs it as `... --dns-responder ...`, and the core runs `--dns-responder-selftest`
// against it before installing it. Those modes must be handled BEFORE any UI is created --
// starting the GUI for them would make the agent respawn the app and the self-test relaunch
// itself endlessly.
let cliExit = runCliMode(args: Array(CommandLine.arguments.dropFirst()))
if cliExit != -1 {
    exit(cliExit)
}

ClusterDeckMain.main()

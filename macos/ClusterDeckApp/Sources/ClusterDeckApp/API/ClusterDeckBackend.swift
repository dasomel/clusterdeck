import ClusterDeckFFI
import Foundation

/// Transport to the Rust core: JSON in, JSON out (see crates/clusterdeck-ffi/src/dispatch.rs).
protocol ClusterDeckBackend: Sendable {
    func invoke(command: String, argsJson: String) async throws -> String
}

/// Error raised by any API call. `message` is the raw core string, which may be a stable code such as
/// `forbidden_caller` (see `APIError.userMessage` / `LoginMessages`).
struct APIError: LocalizedError, Sendable, Hashable {
    var message: String
    var errorDescription: String? { userMessage }
    var failureReason: String? { message }

    /// Raw message translated for display when it is a known stable code, else unchanged.
    var userMessage: String { LoginMessages.translateCode(message) ?? message }

    init(message: String) { self.message = message }
}

/// Real backend calling the UniFFI-generated `invoke`.
struct RustBackend: ClusterDeckBackend {
    func invoke(command: String, argsJson: String) async throws -> String {
        do {
            return try await ClusterDeckFFI.invoke(command: command, argsJson: argsJson)
        } catch let error as FfiError {
            switch error {
            case .Command(let message): throw APIError(message: message)
            case .InvalidJson(let message): throw APIError(message: "invalid JSON: \(message)")
            }
        } catch {
            throw APIError(message: String(describing: error))
        }
    }
}

/// Lifecycle hooks of the core (ADR-0009: shutdown must stop SSH tunnels).
enum CoreLifecycle {
    static func startup() async { await ClusterDeckFFI.startup() }
    static func shutdown() async { await ClusterDeckFFI.shutdown() }
}

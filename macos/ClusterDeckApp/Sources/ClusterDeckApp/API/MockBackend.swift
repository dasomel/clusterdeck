import Foundation

/// Scriptable backend for unit tests and previews; never touches the real core.
final class MockBackend: ClusterDeckBackend, @unchecked Sendable {
    struct Call: Sendable, Hashable { var command: String; var argsJson: String }

    private let lock = NSLock()
    private var _calls: [Call] = []
    private var responses: [String: Result<String, APIError>] = [:]
    private var handler: (@Sendable (String, String) -> Result<String, APIError>?)?

    var calls: [Call] { lock.withLock { _calls } }

    init() {}

    /// Fixed JSON response (use "null" for unit commands).
    func stub(_ command: String, json: String) { lock.withLock { responses[command] = .success(json) } }
    func stubError(_ command: String, message: String) { lock.withLock { responses[command] = .failure(APIError(message: message)) } }
    func setHandler(_ h: @escaping @Sendable (String, String) -> Result<String, APIError>?) { lock.withLock { handler = h } }

    func invoke(command: String, argsJson: String) async throws -> String {
        let (response, h): (Result<String, APIError>?, (@Sendable (String, String) -> Result<String, APIError>?)?) = lock.withLock {
            _calls.append(Call(command: command, argsJson: argsJson))
            return (responses[command], handler)
        }
        if let response { return try response.get() }
        if let r = h?(command, argsJson) { return try r.get() }
        return "null"
    }
}

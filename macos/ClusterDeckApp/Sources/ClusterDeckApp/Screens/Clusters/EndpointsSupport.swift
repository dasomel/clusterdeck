import AppKit
import Foundation

/// Sleeper used for every auto-clear timer so tests can drive time deterministically.
typealias EndpointsSleeper = @Sendable (Duration) async throws -> Void

enum EndpointsLive {
    static let sleeper: EndpointsSleeper = { try await Task.sleep(for: $0) }

    /// Writes `value` to the general pasteboard, flagged as concealed so well-behaved clipboard
    /// managers skip it (nspasteboard.org convention). Returns false when the write failed.
    @MainActor static func writePasteboard(_ value: String) -> Bool {
        let pb = NSPasteboard.general
        pb.clearContents()
        let ok = pb.setString(value, forType: .string)
        pb.setString("", forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        return ok
    }
}

extension Error {
    /// Raw core message (the stable code for service-login errors), else the localized text.
    var endpointsRawMessage: String {
        ((self as? APIError)?.message ?? localizedDescription).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Message for banners (`String(err)` in the React code, with stable codes translated).
    var endpointsDisplayMessage: String {
        (self as? APIError)?.userMessage ?? localizedDescription
    }
}

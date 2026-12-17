import Foundation
import Observation

/// Port of src/hooks/useBusy.ts: tracks which keyed operations are in flight.
@MainActor @Observable
final class BusyTracker {
    private(set) var busyKeys: Set<String> = []
    // Reference counting so overlapping runs of the same key do not clear each other early.
    @ObservationIgnored private var counts: [String: Int] = [:]

    init() {}

    func isBusy(_ key: String) -> Bool { busyKeys.contains(key) }
    var isAnyBusy: Bool { !busyKeys.isEmpty }

    func run<T>(_ key: String, _ body: @MainActor () async throws -> T) async rethrows -> T {
        counts[key, default: 0] += 1
        busyKeys.insert(key)
        defer {
            counts[key, default: 1] -= 1
            if counts[key] ?? 0 <= 0 { counts[key] = nil; busyKeys.remove(key) }
        }
        return try await body()
    }
}

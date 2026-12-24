import Foundation

extension ClusterSession {
    /// Runs one core operation while polling its progress log (ADR-0017 D1). The poll task lives exactly as
    /// long as the operation; a final drain picks up the closing events.
    func tracked<T: Sendable>(_ profileId: String, _ operation: @MainActor () async throws -> T) async throws -> T {
        progress = []
        progressLog = ProgressLog()
        // No slack: an earlier log accepted here could hide the core's reset once the new one passes `since`.
        progressLog.notBeforeMs = Int64(Date().timeIntervalSince1970 * 1000)
        let poll = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: self?.progressInterval ?? .milliseconds(300)) } catch { return }
                await self?.pollProgress(profileId)
            }
        }
        let result: Result<T, Error>
        do { result = .success(try await operation()) } catch { result = .failure(error) }
        poll.cancel()
        await poll.value
        await pollProgress(profileId)
        return try result.get()
    }

    /// A failed poll is ignored: progress is cosmetic and must never fail the operation.
    private func pollProgress(_ profileId: String) async {
        for _ in 0..<2 {
            guard let batch = try? await api.getConnectProgress(profileId, since: progressLog.since) else { return }
            let reset = progressLog.apply(batch)
            progress = progressLog.events
            if !reset { return }
        }
    }
}

import Foundation

/// Silent, bounded retry timing for failed reads (catalog pages, label mixes,
/// connection status). A failure waits progressively longer, retries stop once
/// the delays run out, and an external trigger (pull-to-refresh, a new query, a
/// reconnect) starts a fresh round. Timing is shared with download retries so
/// every silent retry in the app backs off the same way.
enum ReadRetryPolicy {
    static var delays: [TimeInterval] { DownloadRetryPolicy.delays }
    static var maximumAttempts: Int { DownloadRetryPolicy.maximumAttempts }

    /// Delay after the given 1-based attempt, or nil when retries are exhausted.
    static func delay(afterAttempt attempt: Int) -> TimeInterval? {
        DownloadRetryPolicy.delay(afterAttempt: attempt)
    }

    /// A delayed retry may run only while its request is still the newest one
    /// and its task has not been cancelled. Newer queries and refreshes bump
    /// the generation, so their predecessors can never fire a stale read.
    static func isCurrent(request: Int, generation: Int, cancelled: Bool) -> Bool {
        !cancelled && request == generation
    }
}

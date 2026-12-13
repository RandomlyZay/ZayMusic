import Foundation

/// Silent, bounded retry timing shared by download failures and sync reads.
/// The first attempt is the original try; each failure waits progressively
/// longer, and retries stop once the delays run out until an external trigger
/// (reconnect, resume, refresh) resets the tracker.
enum DownloadRetryPolicy {
    static let delays: [TimeInterval] = [2, 5, 15, 60]
    static var maximumAttempts: Int { delays.count + 1 }

    /// Delay after the given 1-based attempt, or nil when retries are exhausted.
    static func delay(afterAttempt attempt: Int) -> TimeInterval? {
        guard attempt >= 1, attempt <= delays.count else { return nil }
        return delays[attempt - 1]
    }
}

/// Per-song attempt counts and retry due dates. An attempted song stays
/// blocked while its retry is not due or its attempts are exhausted, so a
/// failure can never spin the sync loop; ready, active, removed and
/// stream-only songs are handled by the caller/batch before this matters.
struct DownloadRetryTracker: Equatable {
    private var attempts: [String: Int] = [:]
    private var due: [String: Date] = [:]

    var isEmpty: Bool { attempts.isEmpty }

    func attemptCount(for id: String) -> Int { attempts[id] ?? 0 }

    func isExhausted(_ id: String) -> Bool {
        (attempts[id] ?? 0) >= DownloadRetryPolicy.maximumAttempts
    }

    /// Songs the batch must not start yet: retry not due, or exhausted.
    func blocked(at now: Date) -> Set<String> {
        Set(attempts.keys.filter { id in
            isExhausted(id) || (due[id].map { $0 > now } ?? false)
        })
    }

    /// Earliest future retry time among songs that still have retries left.
    func nextDueDate(after now: Date) -> Date? {
        attempts.keys.compactMap { id in
            guard !isExhausted(id), let date = due[id], date > now else { return nil }
            return date
        }.min()
    }

    /// Record a new try. The provisional due date keeps an immediate re-batch
    /// from re-queueing the same song; a later failure keeps this schedule.
    mutating func recordAttempt(_ id: String, at now: Date) {
        guard !id.isEmpty, !isExhausted(id) else { return }
        let attempt = (attempts[id] ?? 0) + 1
        attempts[id] = attempt
        if let delay = DownloadRetryPolicy.delay(afterAttempt: attempt) {
            due[id] = now.addingTimeInterval(delay)
        } else {
            due.removeValue(forKey: id)
        }
    }

    /// Schedule retries for failed songs that were not started by the sync
    /// loop (for example a manual download). Already-scheduled failures keep
    /// their due date, so repeated observations never push retries out.
    mutating func observeFailed(_ ids: [String], at now: Date) {
        for id in ids where !id.isEmpty && attempts[id] == nil {
            recordAttempt(id, at: now)
        }
    }

    mutating func forget(_ ids: some Collection<String>) {
        for id in ids {
            attempts.removeValue(forKey: id)
            due.removeValue(forKey: id)
        }
    }

    mutating func reset() {
        attempts.removeAll()
        due.removeAll()
    }
}

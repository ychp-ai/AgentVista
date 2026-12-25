import Foundation

/// Owns aggregate and single-channel results and startup tasks. DashboardStore owns selection and publication.
@MainActor
final class DashboardChannelCache {
    enum Lookup {
        case current(DashboardDataResult)
        case needsRefresh(DashboardDataResult)
        case miss
    }

    private struct Entry {
        let result: DashboardDataResult
        let revision: UInt64
        let origin: DashboardCacheContext
    }

    private enum Startup {
        case idle
        case loading(DashboardCacheContext)
        case finished
    }

    private var entries: [UsageChannel: Entry] = [:]
    private var startup: Startup = .idle
    private var warmups: [UsageChannel: Task<Void, Never>] = [:]

    private let context: () -> DashboardCacheContext

    init(context: @escaping () -> DashboardCacheContext = { DashboardCacheContext() }) {
        self.context = context
    }

    private func context(at date: Date?) -> DashboardCacheContext {
        var current = context()
        if let date { current.now = date }
        return current
    }

    // An error can surface after the last visible snapshot has expired.
    func canDisplay(_ snapshot: DashboardSnapshot) -> Bool {
        let current = context()
        return current.canDisplay(
            snapshot.cacheContext ?? current, quotas: snapshot.quotas, inference: snapshot.antigravityPlanInference
        )
    }

    func lookup(_ channel: UsageChannel, revision: UInt64, at date: Date? = nil) -> Lookup {
        guard let entry = entries[channel] else { return .miss }
        let current = context(at: date)
        let snapshot = entry.result.snapshot
        guard current.canDisplay(
            entry.origin, quotas: snapshot?.quotas ?? [], inference: snapshot?.antigravityPlanInference
        ) else { return .miss }
        guard entry.revision == revision, current.isFresh(since: entry.origin) else {
            return .needsRefresh(entry.result)
        }
        return .current(entry.result)
    }

    func store(_ result: DashboardDataResult, for channel: UsageChannel, revision: UInt64, at date: Date? = nil) {
        if case .unsupported = result, channel != .all {
            entries[channel] = nil
        } else {
            let origin = result.snapshot?.cacheContext ?? context(at: date)
            entries[channel] = Entry(result: result, revision: revision, origin: origin)
        }
    }

    func beginInitialLoad(at date: Date? = nil) -> Bool {
        guard case .idle = startup else { return false }
        startup = .loading(context(at: date))
        return true
    }

    func isPrewarming(_ channel: UsageChannel) -> Bool {
        guard channel.providers.count == 1 else { return false }
        if case .loading = startup { return true }
        return warmups[channel] != nil
    }

    /// Invalidation can arrive while the client is still preparing its first aggregate.
    func acceptInitial(
        _ initial: InitialDashboardData, revision: UInt64,
        onCompletion: @escaping @MainActor (UsageChannel) -> Void
    ) -> Bool {
        guard case .loading(let startedAt) = startup else {
            for task in initial.channels.values { task.cancel() }
            return false
        }
        startup = .finished
        for (channel, calculation) in initial.channels {
            warmups[channel] = Task { [weak self, aggregate = initial.aggregate] in
                let snapshot = await withTaskCancellationHandler {
                    await calculation.value
                } onCancel: {
                    calculation.cancel()
                }
                guard !Task.isCancelled, let self else { return }
                self.warmups[channel] = nil
                // A missing warmup also wakes the selection so it can fall back to a normal read.
                defer { onCompletion(channel) }
                guard let snapshot, snapshot.channel == channel, self.entries[channel] == nil else { return }
                let result: DashboardDataResult
                switch aggregate {
                case .loaded(_, let summary):
                    result = .loaded(snapshot, summary)
                case .stale(_, let summary, let message):
                    result = .stale(snapshot, summary, message)
                case .empty, .unsupported:
                    return
                }
                self.entries[channel] = Entry(
                    result: result, revision: revision, origin: snapshot.cacheContext ?? startedAt
                )
            }
        }
        return true
    }

    func failInitialLoad() -> Bool {
        guard case .loading = startup else { return false }
        startup = .finished
        return true
    }

    func invalidate() {
        if case .loading = startup { startup = .finished }
        for task in warmups.values { task.cancel() }
        warmups.removeAll()
        entries.removeAll()
    }

    // Task handles can be cancelled without dispatching teardown to the main actor.
    deinit {
        for task in warmups.values { task.cancel() }
    }
}

private extension DashboardDataResult {
    var snapshot: DashboardSnapshot? {
        switch self {
        case .loaded(let snapshot, _), .stale(let snapshot, _, _): snapshot
        case .empty, .unsupported: nil
        }
    }
}

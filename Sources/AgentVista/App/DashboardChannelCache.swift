import Foundation

/// Owns single-channel results and their startup tasks. DashboardStore owns selection and publication.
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
        let cachedAt: Date
    }

    private enum Startup {
        case idle
        case loading(Date)
        case finished
    }

    private var entries: [UsageChannel: Entry] = [:]
    private var startup: Startup = .idle
    private var warmups: [UsageChannel: Task<Void, Never>] = [:]

    func lookup(_ channel: UsageChannel, revision: UInt64, at now: Date = Date()) -> Lookup {
        guard let entry = entries[channel] else { return .miss }
        switch entry.result {
        case .loaded(let snapshot, _), .stale(let snapshot, _, _):
            if snapshot.quotas.contains(where: { $0.resetsAt.map { $0 <= now } ?? false }) {
                return .miss
            }
        case .empty, .unsupported:
            break
        }
        let age = now.timeIntervalSince(entry.cachedAt)
        guard entry.revision == revision, (0..<60).contains(age) else {
            return .needsRefresh(entry.result)
        }
        return .current(entry.result)
    }

    func store(_ result: DashboardDataResult, for channel: UsageChannel, revision: UInt64, at date: Date = Date()) {
        if case .unsupported = result {
            entries[channel] = nil
        } else {
            entries[channel] = Entry(result: result, revision: revision, cachedAt: date)
        }
    }

    func beginInitialLoad(at date: Date = Date()) -> Bool {
        guard case .idle = startup else { return false }
        startup = .loading(date)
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
                self.store(result, for: channel, revision: revision, at: startedAt)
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

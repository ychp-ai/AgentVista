import Foundation
import Observation

/// Observation wakes the visible UI at a boundary even when source polling
/// is disabled. Always use the query client's clock when reading a value.
@MainActor
@Observable
final class DashboardDisplayClock {
    private let client: any DashboardDataClient
    private var revision: UInt64 = 0
    @ObservationIgnored private var boundaryTask: Task<Void, Never>?
    @ObservationIgnored private var deadline: Date?

    init(client: any DashboardDataClient) {
        self.client = client
    }

    var now: Date {
        _ = revision
        return client.displayDate
    }

    func invalidate() {
        deadline = nil
        boundaryTask?.cancel()
        revision &+= 1
    }

    func schedule(
        aggregate: DashboardSnapshot?, selected: DashboardSnapshot?,
        onBoundary: @escaping @MainActor () -> Void
    ) {
        guard aggregate != nil || selected != nil else {
            boundaryTask?.cancel()
            deadline = nil
            return
        }
        let current = client.cacheContext
        var dates = [current.calendar, current.usageCalendar].compactMap {
            $0.dateInterval(of: .day, for: current.now)?.end
        }
        for snapshot in [aggregate, selected].compactMap({ $0 }) {
            dates += snapshot.quotas.compactMap(\.expiresAt)
            if let expiry = snapshot.deepSeekBalance?.expiresAt { dates.append(expiry) }
            if let expiry = snapshot.antigravityPlanInference?.expiresAt { dates.append(expiry) }
        }
        guard let next = dates.filter({ $0 > current.now }).min(), next != deadline else { return }
        deadline = next
        boundaryTask?.cancel()
        let delay = next.timeIntervalSince(current.now)
        boundaryTask = Task { @MainActor in
            do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            guard !Task.isCancelled else { return }
            onBoundary()
        }
    }

    deinit { boundaryTask?.cancel() }
}

import Foundation
import os

/// Only the initializer touches SQLite. The prepared query and its two startup
/// projections share one attribution calculation after releasing the reader.
struct DashboardQuotaQuery: Sendable {
    private let window: DashboardQueryWindow
    private let history: [StoredQuotaEvent]
    private let codexPlan: PlanKind?
    private let liveQuotas: [QuotaSnapshot]
    private let resolved = OSAllocatedUnfairLock<DashboardQuotaAnalysis?>(initialState: nil)

    init(
        store: UsageReader, channel: UsageChannel,
        window: DashboardQueryWindow, liveQuotas: [QuotaSnapshot]
    ) throws {
        self.window = window
        let includesCodex = channel.includes(.codex)
        history = includesCodex ? try store.quotaHistory() : []
        // Account identity stays the same under every usage filter.
        codexPlan = try store.latestExplicitCodexPlan(at: window.nowMilliseconds)
        // In-memory account quotas (Antigravity CLI/Orca, GLM API) are already provider-tagged.
        self.liveQuotas = liveQuotas.filter { $0.provider.isVisible(in: channel) }
    }

    var isResolved: Bool { resolved.withLock { $0 != nil } }

    func analyze(rows: DashboardUsageRows) -> DashboardQuotaAnalysis {
        resolved.withLock { cached in
            if let cached { return cached }
            let result = DashboardQuotaAnalysis(
                window: window, rows: rows, history: history,
                codexPlan: codexPlan, liveQuotas: liveQuotas
            )
            cached = result
            return result
        }
    }
}

struct DashboardQuotaAnalysis {
    let planName: String
    let snapshots: [QuotaSnapshot]
    let issues: [DashboardIssue]
    let history: QuotaHistorySnapshot
    let days: [Date: DailyQuotaStatistics]
    let consumption: QuotaConsumptionHistory

    init(window: DashboardQueryWindow, rows: DashboardUsageRows,
         history events: [StoredQuotaEvent], codexPlan: PlanKind?, liveQuotas: [QuotaSnapshot]) {
        let nowMilliseconds = window.nowMilliseconds
        let quotaHistory = events.filter { $0.observation.observedAtMilliseconds <= nowMilliseconds }
        let tokens = quotaHistory.isEmpty ? [] : rows.historical.compactMap { row -> (Int64, Double)? in
            guard row.provider == .codex else { return nil }
            return (row.observedAtMilliseconds, Double(row.totalTokens))
        }
        let quotaAnalysis = DailyQuotaCalculator.calculate(
            events: quotaHistory, orderedTokens: tokens, calendar: window.usageCalendar
        )
        days = quotaAnalysis.days
        consumption = quotaAnalysis.consumption
        let chartStart = DashboardQueryWindow.milliseconds(for: window.now.addingTimeInterval(-7 * 86_400))
        let first = rows.historical.lowerBound(at: chartStart)
        let chartRows = quotaHistory.isEmpty ? [] : rows.historical[first...].filter { $0.provider == .codex }
        history = QuotaHistorySnapshot.make(events: quotaHistory, usageRows: chartRows, now: window.now)

        // quotaHistory() returns newest first within each kind, including the
        // same fingerprint tie-break as latestQuotas(). Keep display and cutoff separate.
        let latest = events.first { $0.observation.kind == .weekly }?.observation
        let current = Self.quotas(weekly: latest, now: window.now, calendar: window.calendar)
        snapshots = current.quotas + liveQuotas.filter { $0.provider != .codex }
        issues = current.issues
        planName = codexPlan?.displayName ?? DashboardSnapshot.unknownCodexPlan
    }

    /// Weekly consumption, attribution and related issues belong to the provider whose
    /// quota is persisted with its tokens. Keep the account plan available just as in a
    /// filtered database query.
    init(aggregate: DashboardQuotaAnalysis, provider: UsageProvider, now: Date) {
        planName = aggregate.planName
        let channel = UsageChannel(providers: [provider])
        snapshots = aggregate.snapshots.filter { $0.provider.isVisible(in: channel) }
        let attributed = provider.meters.supportsTokenAttribution
        issues = attributed ? aggregate.issues : []
        history = attributed ? aggregate.history : QuotaHistorySnapshot.make(events: [], now: now)
        days = attributed ? aggregate.days : [:]
        consumption = attributed ? aggregate.consumption : QuotaConsumptionHistory()
    }

    private static func quotas(
        weekly: QuotaObservation?,
        now: Date,
        calendar: Calendar
    ) -> (quotas: [QuotaSnapshot], issues: [DashboardIssue]) {
        let nowMilliseconds = DashboardQueryWindow.milliseconds(for: now)
        guard let observation = weekly else { return ([], []) }
        let id = "7d"
        let expectedWindowMinutes = 10_080
        guard observation.windowMinutes == expectedWindowMinutes,
              observation.remaining.isFinite, (0...1).contains(observation.remaining),
              let resetsAt = observation.resetsAtMilliseconds else {
            return ([], [.invalidQuota(id: id)])
        }
        guard resetsAt > nowMilliseconds else {
            return ([], [.expiredQuota(id: id)])
        }
        return ([QuotaSnapshot(
            id: id,
            title: "7 天",
            remaining: observation.remaining,
            resetText: QuotaResetFormatter.string(
                resetsAtMilliseconds: resetsAt, now: now, calendar: calendar
            ),
            resetsAt: Date(timeIntervalSince1970: TimeInterval(resetsAt) / 1_000),
            observedAt: Date(
                timeIntervalSince1970: TimeInterval(observation.observedAtMilliseconds) / 1_000
            )
        )], [])
    }
}

enum QuotaResetFormatter {
    static func string(
        resetsAtMilliseconds: Int64,
        now: Date,
        calendar: Calendar
    ) -> String {
        let resetDate = Date(
            timeIntervalSince1970: TimeInterval(resetsAtMilliseconds) / 1_000
        )
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = calendar.isDate(resetDate, inSameDayAs: now) ? "HH:mm" : "MM-dd"
        return formatter.string(from: resetDate)
    }
}

/// Prefix totals let local periods, UTC days and subscription cycles query the same observations.
struct QuotaConsumptionHistory {
    private var samples: [(date: Date, total: Double)] = []

    var firstDate: Date? { samples.first?.date }

    mutating func append(_ percentagePoints: Double, at date: Date) {
        let total = (samples.last?.total ?? 0) + percentagePoints
        samples.append((date, total))
    }

    func total(from start: Date = .distantPast, before end: Date = .distantFuture) -> QuotaConsumption {
        let lower = firstIndex(onOrAfter: start)
        let upper = firstIndex(onOrAfter: end)
        guard lower < upper else { return QuotaConsumption() }
        let baseline = lower == 0 ? 0 : samples[lower - 1].total
        return QuotaConsumption(samples[upper - 1].total - baseline)
    }

    private func firstIndex(onOrAfter date: Date) -> Int {
        var lower = 0
        var upper = samples.count
        while lower < upper {
            let mid = lower + (upper - lower) / 2
            if samples[mid].date < date {
                lower = mid + 1
            } else {
                upper = mid
            }
        }
        return lower
    }
}

/// Count observed quota declines independently of the same-day samples used for Token estimates.
enum DailyQuotaCalculator {
    // Rollout reset timestamps can jitter by seconds within the same window.
    // Compare against a fixed window reference, not a sliding chain of samples.
    private static func sameResetWindow(_ reference: QuotaObservation, _ current: QuotaObservation) -> Bool {
        guard let first = reference.resetsAtMilliseconds,
              let second = current.resetsAtMilliseconds,
              current.observedAtMilliseconds < first,
              current.observedAtMilliseconds < second else { return false }
        return abs(Double(first) - Double(second)) <= 60_000
    }

    static func calculate(
        events: [StoredQuotaEvent],
        tokens: [(timestamp: Int64, total: Double)],
        calendar: Calendar
    ) -> (days: [Date: DailyQuotaStatistics], consumption: QuotaConsumptionHistory) {
        calculate(events: events, orderedTokens: tokens.sorted { $0.timestamp < $1.timestamp }, calendar: calendar)
    }

    static func calculate(
        events: [StoredQuotaEvent],
        orderedTokens sortedTokens: [(timestamp: Int64, total: Double)],
        calendar: Calendar
    ) -> (days: [Date: DailyQuotaStatistics], consumption: QuotaConsumptionHistory) {
        let groups = Dictionary(grouping: events.filter {
            $0.observation.kind == .weekly && $0.observation.windowMinutes == 10_080
        }, by: { $0.observation.observedAtMilliseconds })
        var tokenIndex = 0
        var cumulativeTokens = 0.0
        var anchorTokens = 0.0
        var anchor: QuotaObservation?
        var previous: QuotaObservation?
        var windowReference: QuotaObservation?
        var result: [Date: DailyQuotaStatistics] = [:]
        var consumption = QuotaConsumptionHistory()
        for timestamp in groups.keys.sorted() {
            while tokenIndex < sortedTokens.count, sortedTokens[tokenIndex].timestamp <= timestamp {
                cumulativeTokens += sortedTokens[tokenIndex].total
                tokenIndex += 1
            }
            let group = groups[timestamp]!.sorted { $0.fingerprint < $1.fingerprint }
            let observation = group[0].observation
            // Concurrent threads can report contradictory snapshots. Do not choose one arbitrarily.
            guard group.allSatisfy({
                $0.observation.remaining == observation.remaining &&
                sameResetWindow(observation, $0.observation) &&
                $0.observation.plan == observation.plan
            }), observation.remaining.isFinite, (0...1).contains(observation.remaining),
               let reset = observation.resetsAtMilliseconds, reset > timestamp else {
                anchor = nil
                previous = nil
                windowReference = nil
                continue
            }
            let date = Date(timeIntervalSince1970: Double(timestamp) / 1_000)
            let day = calendar.startOfDay(for: date)
            let changedPlan = previous.map { $0.plan != observation.plan } ?? false
            let changedReset = windowReference.map { !sameResetWindow($0, observation) } ?? false
            let changedWindow = changedPlan || changedReset
            if windowReference == nil || changedWindow { windowReference = observation }
            if let previous, !changedWindow {
                consumption.append(max(0, previous.remaining - observation.remaining) * 100, at: date)
            }
            if let previous, previous.remaining != observation.remaining {
                let reason = changedPlan ? "套餐变化" : changedReset ? "重置时间变化" :
                    observation.remaining > previous.remaining ? "额度回升" : "额度消耗"
                result[day, default: DailyQuotaStatistics()].changes.append(DailyQuotaChange(
                    id: group[0].fingerprint, observedAt: date,
                    remaining: observation.remaining, reason: reason
                ))
            }
            if let start = anchor,
               !changedWindow,
               calendar.isDate(Date(timeIntervalSince1970: Double(start.observedAtMilliseconds) / 1_000), inSameDayAs: date),
               observation.remaining <= start.remaining {
                let consumed = (start.remaining - observation.remaining) * 100
                if consumed > 0 {
                    let matched = cumulativeTokens - anchorTokens
                    if matched > 0 {
                        result[day, default: DailyQuotaStatistics()].consumedPercentagePoints += consumed
                        result[day, default: DailyQuotaStatistics()].matchedTokens += matched
                    }
                    anchor = observation
                    anchorTokens = cumulativeTokens
                }
            } else {
                anchor = observation
                anchorTokens = cumulativeTokens
            }
            previous = observation
        }
        return (result, consumption)
    }
}

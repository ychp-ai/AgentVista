import Foundation

enum UsageCalendar {
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        if let utc = TimeZone(secondsFromGMT: 0) {
            calendar.timeZone = utc
        }
        return calendar
    }
}

/// Time and preference inputs shared by cached results and deferred projections.
struct DashboardCacheContext: Sendable {
    var now: Date = Date()
    var calendar: Calendar = .current
    var usageCalendar: Calendar = UsageCalendar.utc
    var firstSubscriptionDate: Date?

    private var cycle: SubscriptionCycle? {
        firstSubscriptionDate.flatMap {
            SubscriptionCycleCalculator.cycle(containing: now, firstSubscribedAt: $0, calendar: calendar)
        }
    }

    func hasSamePeriods(as original: Self) -> Bool {
        calendar == original.calendar && usageCalendar == original.usageCalendar
            && calendar.isDate(now, inSameDayAs: original.now)
            && usageCalendar.isDate(now, inSameDayAs: original.now)
            && firstSubscriptionDate == original.firstSubscriptionDate && cycle == original.cycle
    }

    func canDisplay(
        _ original: Self, quotas: [QuotaSnapshot], inference: AntigravityPlanInference?
    ) -> Bool {
        hasSamePeriods(as: original) && quotas.allSatisfy { $0.isCurrent(at: now) }
            && (inference?.isCurrent(at: now) ?? true)
    }

    func isFresh(since original: Self) -> Bool {
        (0..<60).contains(now.timeIntervalSince(original.now))
    }
}

/// Overview periods follow the local calendar. Daily charts can use a different
/// calendar (UTC in production). All readers share the same inclusive instant.
struct DashboardQueryWindow {
    let now: Date
    let calendar: Calendar
    let usageCalendar: Calendar
    let todayStart: Date
    let sevenDayStart: Date
    let thirtyDayStart: Date
    let usageTodayStart: Date
    let usageThirtyDayStart: Date
    let firstSubscriptionDate: Date?
    let subscriptionCycle: SubscriptionCycle?

    var cacheContext: DashboardCacheContext {
        DashboardCacheContext(
            now: now, calendar: calendar, usageCalendar: usageCalendar, firstSubscriptionDate: firstSubscriptionDate
        )
    }

    var nowMilliseconds: Int64 { Self.milliseconds(for: now) }
    var end: Int64 { nowMilliseconds == Int64.max ? nowMilliseconds : nowMilliseconds + 1 }
    var todayStartMilliseconds: Int64 { Self.milliseconds(for: todayStart) }
    var sevenDayStartMilliseconds: Int64 { Self.milliseconds(for: sevenDayStart) }
    var thirtyDayStartMilliseconds: Int64 { Self.milliseconds(for: thirtyDayStart) }

    init(now: Date, calendar: Calendar, usageCalendar: Calendar?, firstSubscriptionDate: Date?) throws {
        let todayStart = calendar.startOfDay(for: now)
        let resolvedUsageCalendar = usageCalendar ?? calendar
        let usageTodayStart = resolvedUsageCalendar.startOfDay(for: now)
        guard
            let sevenDayStart = calendar.date(byAdding: .day, value: -6, to: todayStart),
            let thirtyDayStart = calendar.date(byAdding: .day, value: -29, to: todayStart),
            let usageThirtyDayStart = resolvedUsageCalendar.date(
                byAdding: .day,
                value: -29,
                to: usageTodayStart
            )
        else {
            throw DashboardQueryError.invalidCalendarBoundary
        }
        self.now = now
        self.calendar = calendar
        self.usageCalendar = resolvedUsageCalendar
        self.todayStart = todayStart
        self.sevenDayStart = sevenDayStart
        self.thirtyDayStart = thirtyDayStart
        self.usageTodayStart = usageTodayStart
        self.usageThirtyDayStart = usageThirtyDayStart
        self.firstSubscriptionDate = firstSubscriptionDate
        subscriptionCycle = firstSubscriptionDate.flatMap {
            SubscriptionCycleCalculator.cycle(
                containing: now,
                firstSubscribedAt: $0,
                calendar: calendar
            )
        }
    }

    static func milliseconds(for date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.towardZero))
    }
}

/// All periods share the original event buffers. Only the cumulative overview and
/// provider summaries use unbounded rows when clocks are ahead of now.
struct DashboardUsageRows {
    let all: UsageEventSlice
    let historical: UsageEventSlice
    let today: UsageEventSlice
    let sevenDays: UsageEventSlice
    let thirtyDays: UsageEventSlice
    let subscription: UsageEventSlice?

    init(_ rows: [StoredUsageQueryRow], window: DashboardQueryWindow) {
        self.init(UsageEventSlice(rows), window: window)
    }

    init(_ rows: UsageEventSlice, window: DashboardQueryWindow) {
        all = rows
        let history = all[..<all.lowerBound(at: window.end)]
        historical = history
        func since(_ start: Int64) -> UsageEventSlice {
            history[history.lowerBound(at: start)...]
        }
        today = since(window.todayStartMilliseconds)
        sevenDays = since(window.sevenDayStartMilliseconds)
        thirtyDays = since(window.thirtyDayStartMilliseconds)
        subscription = window.subscriptionCycle.map { since(DashboardQueryWindow.milliseconds(for: $0.start)) }
    }
}

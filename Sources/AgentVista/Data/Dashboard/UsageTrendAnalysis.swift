import Foundation

struct UsageTrendAnalysis {
    let rows: DashboardUsageRows
    let window: DashboardQueryWindow
    let consumption: QuotaConsumptionHistory
    var history: DashboardHistoryAnalysis? = nil

    func periods(worktimeByPeriodID: [String: Int64]) throws -> [PeriodUsage] {
        var periods = try [
            period(id: "today", title: "今日", rows: rows.today, consumption: consumption.total(from: window.todayStart)),
            period(id: "sevenDays", title: "7 日", rows: rows.sevenDays, consumption: consumption.total(from: window.sevenDayStart)),
            period(id: "thirtyDays", title: "30 日", rows: rows.thirtyDays, consumption: consumption.total(from: window.thirtyDayStart)),
            period(id: "allTime", title: "累计", rows: rows.all, consumption: consumption.total())
        ]
        if let subscriptionCycle = window.subscriptionCycle, let subscriptionRows = rows.subscription {
            periods.insert(
                try period(
                    id: "subscriptionCycle",
                    title: "当前订阅周期",
                    rows: subscriptionRows,
                    consumption: consumption.total(from: subscriptionCycle.start)
                ),
                at: periods.count - 1
            )
        }
        for index in periods.indices {
            periods[index].aiWorktimeMilliseconds = worktimeByPeriodID[periods[index].id] ?? 0
        }
        return periods
    }

    func days(quotaDays: [Date: DailyQuotaStatistics]) throws -> [DailyUsage] {
        try dailyUsage(
            from: rows.historical,
            quotaDays: quotaDays,
            consumption: consumption,
            minimumStart: window.usageThirtyDayStart,
            through: window.usageTodayStart,
            calendar: window.usageCalendar
        )
    }

    func subscriptionCycles() throws -> [DailyUsage] {
        try subscriptionCycleUsage(
            from: rows.historical,
            consumption: consumption,
            firstSubscribedAt: window.firstSubscriptionDate,
            through: window.now,
            calendar: window.calendar
        )
    }

    private func period(
        id: String,
        title: String,
        rows: UsageEventSlice,
        consumption: QuotaConsumption
    ) throws -> PeriodUsage {
        let aggregate = try UsageAggregate(rows: rows)
        return PeriodUsage(
            id: id,
            title: title,
            total: Int(clamping: aggregate.total),
            uncachedInput: Int(clamping: aggregate.uncachedInput),
            cachedInput: Int(clamping: aggregate.cachedInput),
            output: Int(clamping: try checkedAdd(
                aggregate.visibleOutput, aggregate.reasoning, context: "period.raw_output"
            )),
            reasoning: Int(clamping: aggregate.reasoning),
            quotaConsumption: consumption
        )
    }

    private func dailyUsage(
        from rows: UsageEventSlice,
        quotaDays: [Date: DailyQuotaStatistics],
        consumption: QuotaConsumptionHistory,
        minimumStart: Date,
        through endDay: Date,
        calendar: Calendar
    ) throws -> [DailyUsage] {
        guard !rows.isEmpty || !quotaDays.isEmpty || consumption.firstDate != nil else { return [] }

        var remaining = rows
        var earliestDay = min(minimumStart, quotaDays.keys.min() ?? minimumStart)
        if let firstDate = consumption.firstDate {
            earliestDay = min(earliestDay, calendar.startOfDay(for: firstDate))
        }
        if let first = rows.first {
            let date = Date(timeIntervalSince1970: Double(first.observedAtMilliseconds) / 1_000)
            earliestDay = min(earliestDay, calendar.startOfDay(for: date))
        }

        var result: [DailyUsage] = []
        var day = earliestDay
        while day <= endDay {
            guard let next = calendar.date(byAdding: .day, value: 1, to: day), next > day else {
                throw DashboardQueryError.invalidCalendarBoundary
            }
            let components = calendar.dateComponents([.year, .month, .day], from: day)
            guard let year = components.year, let month = components.month, let dayNumber = components.day else {
                throw DashboardQueryError.invalidCalendarBoundary
            }
            let (aggregate, models) = try consume(&remaining, before: next, context: "daily")
            result.append(DailyUsage(
                id: String(format: "%04d-%02d-%02d", year, month, dayNumber),
                day: String(format: "%d/%d", month, dayNumber),
                total: Int(clamping: aggregate.total),
                uncachedInput: Int(clamping: aggregate.uncachedInput),
                cachedInput: Int(clamping: aggregate.cachedInput),
                output: Int(clamping: aggregate.visibleOutput),
                reasoning: Int(clamping: aggregate.reasoning),
                estimatedCostUSD: models.estimatedCostUSD,
                unpricedModelCount: models.unpricedModelCount,
                referencePricedModelCount: models.referencePricedModelCount,
                modelEntries: models.entries,
                quotaConsumption: consumption.total(from: day, before: next)
            ))
            result[result.count - 1].quotaStatistics = quotaDays[day] ?? DailyQuotaStatistics()
            day = next
        }
        return result
    }

    private func subscriptionCycleUsage(
        from rows: UsageEventSlice,
        consumption: QuotaConsumptionHistory,
        firstSubscribedAt: Date?,
        through now: Date,
        calendar: Calendar
    ) throws -> [DailyUsage] {
        guard let firstSubscribedAt, firstSubscribedAt <= now else { return [] }

        var remaining = rows.drop { row in
            Date(timeIntervalSince1970: Double(row.observedAtMilliseconds) / 1_000) < firstSubscribedAt
        }
        var result: [DailyUsage] = []
        var cycleIndex = 0
        while true {
            guard let start = calendar.date(
                byAdding: .month,
                value: cycleIndex,
                to: firstSubscribedAt
            ), start <= now,
            let end = calendar.date(
                byAdding: .month,
                value: cycleIndex + 1,
                to: firstSubscribedAt
            ), end > start else {
                break
            }
            let (aggregate, models) = try consume(&remaining, before: end, context: "subscriptionCycle")
            result.append(DailyUsage(
                id: subscriptionCycleID(for: start, calendar: calendar),
                day: subscriptionCycleLabel(start: start, end: end, calendar: calendar),
                total: Int(clamping: aggregate.total),
                uncachedInput: Int(clamping: aggregate.uncachedInput),
                cachedInput: Int(clamping: aggregate.cachedInput),
                output: Int(clamping: aggregate.visibleOutput),
                reasoning: Int(clamping: aggregate.reasoning),
                estimatedCostUSD: models.estimatedCostUSD,
                unpricedModelCount: models.unpricedModelCount,
                referencePricedModelCount: models.referencePricedModelCount,
                modelEntries: models.entries,
                quotaConsumption: consumption.total(from: start, before: end)
            ))
            cycleIndex += 1
        }
        return result
    }

    /// Date comparisons preserve fractional subscription boundaries. Cache only
    /// the raw totals for identical rows, never the label or quota attribution.
    private func consume(
        _ remaining: inout UsageEventSlice,
        before end: Date,
        context: String
    ) throws -> (UsageAggregate, ModelUsageRanking) {
        let upper = remaining.lowerBound {
            Date(timeIntervalSince1970: Double($0.observedAtMilliseconds) / 1_000) < end
        }
        let rows = remaining[..<upper]
        remaining = remaining[upper...]
        if let totals = history?.trendTotals(for: rows.indices) { return totals }

        var aggregate = UsageAggregate()
        var models: [String: UsageAggregate] = [:]
        for row in rows {
            try aggregate.add(row, context: context)
            try models[row.model, default: UsageAggregate()].add(row, context: context)
        }
        let totals = (aggregate, ModelUsageAnalysis.modelRanking(from: models, overall: aggregate.total))
        history?.saveTrendTotals(totals, for: rows.indices)
        return totals
    }

    private func subscriptionCycleID(for date: Date, calendar: Calendar) -> String {
        let components = calendar.dateComponents(
            [.year, .month, .day, .hour, .minute],
            from: date
        )
        return String(
            format: "%04d-%02d-%02dT%02d:%02d",
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0
        )
    }

    private func subscriptionCycleLabel(start: Date, end: Date, calendar: Calendar) -> String {
        let startComponents = calendar.dateComponents([.month, .day], from: start)
        let endComponents = calendar.dateComponents([.month, .day], from: end)
        return String(
            format: "%d/%d–%d/%d",
            startComponents.month ?? 0,
            startComponents.day ?? 0,
            endComponents.month ?? 0,
            endComponents.day ?? 0
        )
    }
}

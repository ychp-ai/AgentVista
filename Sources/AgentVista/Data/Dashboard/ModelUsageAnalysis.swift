import Foundation

enum ModelUsageAnalysis {
    static func rankings(for rows: DashboardUsageRows) throws -> ModelUsageSnapshot {
        try ModelUsageSnapshot(
            today: rows.today.totals().ranking(),
            sevenDays: rows.sevenDays.totals().ranking(),
            thirtyDays: rows.thirtyDays.totals().ranking(),
            subscriptionCycle: rows.subscription?.totals().ranking() ?? .empty,
            allTime: rows.historical.totals().ranking()
        )
    }

    static func providerSummaries(for rows: DashboardUsageRows) throws -> [ProviderUsageSummary] {
        let all = try rows.all.totals()
        let today = try rows.today.totals()
        let week = try rows.sevenDays.totals()
        let month = try rows.thirtyDays.totals()
        let subscription = try rows.subscription?.totals()
        return try UsageProvider.allCases.compactMap { provider in
            guard let models = all.providers[provider] else { return nil }
            func total(_ counts: UsageTotals) throws -> Int {
                try Int(clamping: counts.aggregate(for: provider).total)
            }
            let pricing = try modelRanking(from: models, overall: all.aggregate(for: provider).total)
            return try ProviderUsageSummary(
                provider: provider, todayTokens: total(today), sevenDayTokens: total(week),
                thirtyDayTokens: total(month), subscriptionCycleTokens: subscription.map(total),
                allTimeTokens: pricing.totalTokens, estimatedCostUSD: pricing.estimatedCostUSD,
                referencePricedModelCount: pricing.referencePricedModelCount
            )
        }
    }

    static func modelRanking(from totals: [String: UsageAggregate], overall: Int64) -> ModelUsageRanking {
        guard overall > 0 else { return .empty }

        let ordered = totals.sorted { left, right in
            left.value.total == right.value.total
                ? left.key < right.key
                : left.value.total > right.value.total
        }
        var estimatedCostUSD = 0.0
        var unpricedModelCount = 0
        var referencePricedModelCount = 0
        let entries = ordered.map { model, aggregate in
            let rule = ModelPricingCatalog.rule(for: model)
            let estimatedCost = rule?.estimate(
                uncachedInputTokens: aggregate.uncachedInput,
                cachedInputTokens: aggregate.cachedInput,
                visibleOutputTokens: aggregate.visibleOutput,
                reasoningTokens: aggregate.reasoning
            )
            if let estimatedCost {
                estimatedCostUSD += estimatedCost
            } else {
                unpricedModelCount += 1
            }
            if ModelPricingCatalog.usesReferencePricing(for: model) {
                referencePricedModelCount += 1
            }
            return ModelUsageEntry(
                model: model,
                totalTokens: Int(clamping: aggregate.total),
                uncachedInputTokens: Int(clamping: aggregate.uncachedInput),
                cachedInputTokens: Int(clamping: aggregate.cachedInput),
                visibleOutputTokens: Int(clamping: aggregate.visibleOutput),
                reasoningTokens: Int(clamping: aggregate.reasoning),
                share: min(max(Double(aggregate.total) / Double(overall), 0), 1),
                estimatedCostUSD: estimatedCost
            )
        }
        return ModelUsageRanking(
            entries: entries,
            totalTokens: Int(clamping: overall),
            estimatedCostUSD: estimatedCostUSD,
            unpricedModelCount: unpricedModelCount,
            referencePricedModelCount: referencePricedModelCount
        )
    }

    static func models(from rows: UsageEventSlice) throws -> [ModelUsage] {
        var totals: [String: Int64] = [:]
        var overall: Int64 = 0
        for row in rows {
            totals[row.model] = try checkedAdd(
                totals[row.model, default: 0], row.totalTokens, context: "model.total"
            )
            overall = try checkedAdd(overall, row.totalTokens, context: "models.total")
        }
        guard overall > 0 else { return [] }

        let ordered = totals.sorted { left, right in
            left.value == right.value ? left.key < right.key : left.value > right.value
        }
        var remainingShare = 1.0
        return ordered.map { name, total in
            let rawShare = Double(total) / Double(overall)
            let share = min(max(rawShare, 0), remainingShare)
            remainingShare = max(remainingShare - share, 0)
            return ModelUsage(id: name, name: name, share: share)
        }
    }

    static func replyCostEstimate(
        from modelTotals: [String: UsageAggregate]
    ) -> (
        breakdown: ModelCostBreakdown?,
        unpricedModelCount: Int,
        referencePricedModelCount: Int
    ) {
        var breakdown = ModelCostBreakdown()
        var pricedModelCount = 0
        var unpricedModelCount = 0
        var referencePricedModelCount = 0
        for (model, aggregate) in modelTotals {
            guard let rule = ModelPricingCatalog.rule(for: model) else {
                unpricedModelCount += 1
                continue
            }
            pricedModelCount += 1
            breakdown.add(rule.estimateBreakdown(
                uncachedInputTokens: aggregate.uncachedInput,
                cachedInputTokens: aggregate.cachedInput,
                visibleOutputTokens: aggregate.visibleOutput,
                reasoningTokens: aggregate.reasoning
            ))
            if ModelPricingCatalog.usesReferencePricing(for: model) {
                referencePricedModelCount += 1
            }
        }
        return (
            pricedModelCount > 0 ? breakdown : nil,
            unpricedModelCount,
            referencePricedModelCount
        )
    }
}

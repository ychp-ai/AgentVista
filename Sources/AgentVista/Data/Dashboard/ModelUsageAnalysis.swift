import Foundation

enum ModelUsageAnalysis {
    static func rankings(for rows: DashboardUsageRows) throws -> ModelUsageSnapshot {
        ModelUsageSnapshot(
            today: try modelRanking(from: rows.today),
            sevenDays: try modelRanking(from: rows.sevenDays),
            thirtyDays: try modelRanking(from: rows.thirtyDays),
            subscriptionCycle: try modelRanking(from: rows.subscription ?? []),
            allTime: try modelRanking(from: rows.historical)
        )
    }

    static func providerSummaries(for rows: DashboardUsageRows) throws -> [ProviderUsageSummary] {
        try UsageProvider.allCases.compactMap { provider in
            let all = rows.all.lazy.filter { $0.provider == provider }
            guard !all.isEmpty else { return nil }
            func total(_ rows: UsageEventSlice) throws -> Int {
                var sum: Int64 = 0
                for row in rows where row.provider == provider {
                    sum = try checkedAdd(sum, row.totalTokens, context: "provider.total")
                }
                return Int(clamping: sum)
            }
            let pricing = try modelRanking(from: all)
            return try ProviderUsageSummary(provider: provider, todayTokens: total(rows.today),
                sevenDayTokens: total(rows.sevenDays), thirtyDayTokens: total(rows.thirtyDays),
                subscriptionCycleTokens: rows.subscription.map { try total($0) }, allTimeTokens: pricing.totalTokens,
                estimatedCostUSD: pricing.estimatedCostUSD,
                referencePricedModelCount: pricing.referencePricedModelCount)
        }
    }

    static func modelRanking(from rows: some Sequence<StoredUsageQueryRow>) throws -> ModelUsageRanking {
        var totals: [String: UsageAggregate] = [:]
        var overall: Int64 = 0
        for row in rows {
            try totals[row.model, default: UsageAggregate()].add(row, context: "model.\(row.model)")
            overall = try checkedAdd(overall, row.totalTokens, context: "models.total")
        }
        return modelRanking(from: totals, overall: overall)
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

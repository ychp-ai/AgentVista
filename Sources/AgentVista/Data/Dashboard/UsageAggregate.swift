import Foundation

enum DashboardQueryError: Error, Equatable {
    case invalidCalendarBoundary
    case tokenOverflow(context: String)
}

struct UsageAggregate: Sendable {
    var uncachedInput: Int64 = 0
    var cachedInput: Int64 = 0
    var visibleOutput: Int64 = 0
    var reasoning: Int64 = 0
    var total: Int64 = 0

    init() {}

    mutating func merge(_ other: Self) throws {
        uncachedInput = try checkedAdd(uncachedInput, other.uncachedInput, context: "usage.uncached")
        cachedInput = try checkedAdd(cachedInput, other.cachedInput, context: "usage.cached")
        visibleOutput = try checkedAdd(visibleOutput, other.visibleOutput, context: "usage.visible")
        reasoning = try checkedAdd(reasoning, other.reasoning, context: "usage.reasoning")
        total = try checkedAdd(total, other.total, context: "usage.total")
    }

    mutating func add(_ row: StoredUsageQueryRow, context: @autoclosure () -> String) throws {
        uncachedInput = try checkedAdd(uncachedInput, row.uncachedInputTokens, context: "\(context()).uncached")
        cachedInput = try checkedAdd(cachedInput, row.cachedInputTokens, context: "\(context()).cached")
        visibleOutput = try checkedAdd(visibleOutput, row.visibleOutputTokens, context: "\(context()).visible")
        reasoning = try checkedAdd(reasoning, row.reasoningTokens, context: "\(context()).reasoning")
        total = try checkedAdd(total, row.totalTokens, context: "\(context()).total")
    }
}

// Interpolated labels are needed only on overflow, never on a successful add.
func checkedAdd(_ left: Int64, _ right: Int64, context: @autoclosure () -> String) throws -> Int64 {
    let (sum, overflow) = left.addingReportingOverflow(right)
    guard !overflow else { throw DashboardQueryError.tokenOverflow(context: context()) }
    return sum
}

/// Keep integer counters until the final model ranking. Rounding or pricing
/// each bucket separately would change cost estimates at window boundaries.
struct UsageTotals: Sendable {
    private(set) var providers: [UsageProvider: [String: UsageAggregate]] = [:]

    mutating func add(_ rows: ArraySlice<StoredUsageQueryRow>) throws {
        for row in rows {
            try providers[row.provider, default: [:]][row.model, default: UsageAggregate()]
                .add(row, context: "usage")
        }
    }

    mutating func merge(_ other: Self) throws {
        for (provider, models) in other.providers {
            for (model, counts) in models {
                try providers[provider, default: [:]][model, default: UsageAggregate()].merge(counts)
            }
        }
    }

    func selecting(_ provider: UsageProvider) -> Self {
        var result = Self()
        result.providers[provider] = providers[provider]
        return result
    }

    func aggregate(for provider: UsageProvider? = nil) throws -> UsageAggregate {
        var value = UsageAggregate()
        for (source, models) in providers where provider == nil || provider == source {
            for counts in models.values { try value.merge(counts) }
        }
        return value
    }

    func ranking() throws -> ModelUsageRanking {
        var models: [String: UsageAggregate] = [:]
        for group in providers.values {
            for (name, value) in group { try models[name, default: UsageAggregate()].merge(value) }
        }
        return try ModelUsageAnalysis.modelRanking(from: models, overall: aggregate().total)
    }
}

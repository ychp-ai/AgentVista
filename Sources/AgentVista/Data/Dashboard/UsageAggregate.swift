import Foundation

enum DashboardQueryError: Error, Equatable {
    case invalidCalendarBoundary
    case tokenOverflow(context: String)
}

struct UsageAggregate {
    var uncachedInput: Int64 = 0
    var cachedInput: Int64 = 0
    var visibleOutput: Int64 = 0
    var reasoning: Int64 = 0
    var total: Int64 = 0

    init() {}

    init(rows: UsageEventSlice) throws {
        for row in rows {
            try add(row, context: "usage")
        }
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

import Foundation

struct ActivityRankingQuery: Sendable {
    let counts: [StoredDashboardActivityCount]

    init(counts: [StoredDashboardActivityCount]) {
        self.counts = counts
    }

    init(store: UsageReader, window: DashboardQueryWindow, channel: UsageChannel) throws {
        counts = try store.dashboardActivityCounts(
            todayStart: window.todayStartMilliseconds,
            sevenDayStart: window.sevenDayStartMilliseconds,
            thirtyDayStart: window.thirtyDayStartMilliseconds,
            toMilliseconds: window.end,
            channel: channel
        )
    }

    /// Reuse the per-turn SQL counts instead of scanning raw activities for
    /// each kind and window. Byte keys preserve SQLite's BINARY collation.
    func rankings() throws -> ActivityRankingSnapshot {
        var skills: [Data: NameTotals] = [:]
        var tools: [Data: NameTotals] = [:]
        for row in counts {
            let key = Data(row.name.utf8)
            switch row.kind {
            case .skill: skills[key, default: NameTotals(name: row.name)].add(row)
            case .tool: tools[key, default: NameTotals(name: row.name)].add(row)
            }
        }
        func ranking(_ period: KeyPath<NameTotals, Int64>) throws -> ActivityRanking {
            let skillCounts = ordered(skills, period: period)
            let toolCounts = ordered(tools, period: period)
            return ActivityRanking(
                skills: try groupedSkillRanking(from: skillCounts),
                tools: toolCounts.prefix(20).map {
                    ActivityRankingEntry(name: $0.name, count: Int(clamping: $0.count))
                }
            )
        }
        return try ActivityRankingSnapshot(
            today: ranking(\.today), sevenDays: ranking(\.sevenDays),
            thirtyDays: ranking(\.thirtyDays), allTime: ranking(\.allTime)
        )
    }

    private struct NameTotals {
        let name: String
        var today: Int64 = 0
        var sevenDays: Int64 = 0
        var thirtyDays: Int64 = 0
        var allTime: Int64 = 0

        // Each group counts disjoint rows of the same SQLite table.
        mutating func add(_ row: StoredDashboardActivityCount) {
            today += Int64(row.today)
            sevenDays += Int64(row.sevenDays)
            thirtyDays += Int64(row.thirtyDays)
            allTime += Int64(row.allTime)
        }
    }

    private func ordered(
        _ totals: [Data: NameTotals], period: KeyPath<NameTotals, Int64>
    ) -> [StoredActivityCount] {
        totals.values.compactMap { total -> StoredActivityCount? in
            let count = total[keyPath: period]
            return count > 0 ? StoredActivityCount(name: total.name, count: count) : nil
        }.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            return $0.name.utf8.lexicographicallyPrecedes($1.name.utf8)
        }
    }

    private func groupedSkillRanking(
        from counts: [StoredActivityCount],
        limit: Int = 20
    ) throws -> [ActivityRankingEntry] {
        struct Group {
            var total: Int64 = 0
            var standalone: Int64 = 0
            var details: [String: Int64] = [:]
        }

        var groups: [String: Group] = [:]
        for item in counts {
            let parts = item.name.split(
                separator: ":",
                maxSplits: 1,
                omittingEmptySubsequences: false
            )
            let hasNamespace = parts.count == 2 && !parts[0].isEmpty && !parts[1].isEmpty
            let groupName = hasNamespace ? String(parts[0]) : item.name
            var group = groups[groupName] ?? Group()
            group.total = try checkedAdd(
                group.total,
                item.count,
                context: "activity.skills.\(groupName)"
            )
            if hasNamespace {
                group.details[String(parts[1])] = item.count
            } else {
                group.standalone = try checkedAdd(
                    group.standalone,
                    item.count,
                    context: "activity.skills.\(groupName).standalone"
                )
            }
            groups[groupName] = group
        }

        return groups.map { name, group in
            var details = group.details.map { detailName, count in
                ActivityRankingDetail(name: detailName, count: Int(clamping: count))
            }
            if !details.isEmpty, group.standalone > 0 {
                details.append(
                    ActivityRankingDetail(
                        name: "直接使用",
                        count: Int(clamping: group.standalone)
                    )
                )
            }
            details.sort { left, right in
                if left.count != right.count { return left.count > right.count }
                return left.name < right.name
            }
            return ActivityRankingEntry(
                name: name,
                count: Int(clamping: group.total),
                details: details
            )
        }
        .sorted { left, right in
            if left.count != right.count { return left.count > right.count }
            return left.name < right.name
        }
        .prefix(limit)
        .map { $0 }
    }
}

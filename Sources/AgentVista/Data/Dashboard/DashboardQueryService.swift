import Foundation

enum CodexUsageCalendar {
    static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        if let utc = TimeZone(secondsFromGMT: 0) {
            calendar.timeZone = utc
        }
        return calendar
    }
}

final class DashboardQueryService: @unchecked Sendable {
    private let store: UsageStore

    init(store: UsageStore) {
        self.store = store
    }

    func snapshot(
        now: Date,
        calendar: Calendar,
        usageCalendar: Calendar? = nil,
        firstSubscriptionDate: Date? = nil,
        channel: UsageChannel = .all,
        antigravityQuotas: [QuotaSnapshot] = [],
        antigravityPlanInference: AntigravityPlanInference? = nil,
        threadTitlesByThreadID: [String: String] = [:],
        parentThreadIDsByChildThreadID: [String: String] = [:],
        childThreadRelationsByChildThreadID: [String: CodexChildThreadRelation] = [:],
        workspaceConfigurationIDsByThreadID: [String: String] = [:]
    ) throws -> DashboardSnapshot {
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

        let end = exclusiveEndMilliseconds(for: now)
        let nowMilliseconds = milliseconds(for: now)
        // Read each selected usage event once. The bounded periods are subsets of
        // the same ordered rows, so they do not need additional SQLite scans.
        let allRows = try store.usageEvents(channel: channel)
        let historicalRows = allRows.filter { $0.observedAtMilliseconds < end }
        let todayStartMilliseconds = milliseconds(for: todayStart)
        let sevenDayStartMilliseconds = milliseconds(for: sevenDayStart)
        let thirtyDayStartMilliseconds = milliseconds(for: thirtyDayStart)
        let todayRows = historicalRows.filter { $0.observedAtMilliseconds >= todayStartMilliseconds }
        let sevenDayRows = historicalRows.filter { $0.observedAtMilliseconds >= sevenDayStartMilliseconds }
        let thirtyDayRows = historicalRows.filter { $0.observedAtMilliseconds >= thirtyDayStartMilliseconds }
        let workspaceConfigurations = try store.workspaceConfigurations()
        let workspaceAliases = makeWorkspaceUsageAliases(
            from: historicalRows,
            explicitAliases: try store.workspaceAliases(),
            catalog: try store.workspaceCatalog(),
            configurations: workspaceConfigurations,
            configurationBindings: try store.workspaceConfigurationBindings()
        )
        let trendRows = historicalRows
        let activityCounts = try store.dashboardActivityCounts(
            todayStart: todayStartMilliseconds,
            sevenDayStart: sevenDayStartMilliseconds,
            thirtyDayStart: thirtyDayStartMilliseconds,
            toMilliseconds: end,
            channel: channel
        )
        let sessions = try store.sessions(channel: channel)
        let matchingThreadIDs = Set(allRows.map(\.threadID))
            .union(activityCounts.map(\.threadID)).union(sessions.map(\.threadID))
        let lifecycleRows = try store.turnLifecycleEvents(toMilliseconds: end, channel: channel).filter {
            channel == .all || matchingThreadIDs.contains($0.threadID)
        }
        var sourceKindsByThread = sessions.reduce(into: [String: CodexSourceKind]()) {
            $0[$1.threadID] = $1.sourceKind
        }
        for row in historicalRows where sourceKindsByThread[row.threadID] == nil {
            sourceKindsByThread[row.threadID] = row.sourceKind
        }
        var resolvedParentThreadIDs = parentThreadIDsByChildThreadID
        var childCreatedAtMilliseconds = sessions.reduce(into: [String: Int64]()) {
            result, session in
            if let createdAtMilliseconds = session.createdAtMilliseconds {
                result[session.threadID] = createdAtMilliseconds
            }
        }
        for (childThreadID, relation) in childThreadRelationsByChildThreadID {
            resolvedParentThreadIDs[childThreadID] = relation.parentThreadID
            childCreatedAtMilliseconds[childThreadID] = relation.childCreatedAtMilliseconds
        }
        if channel != .all {
            resolvedParentThreadIDs = resolvedParentThreadIDs.filter {
                matchingThreadIDs.contains($0.key) && matchingThreadIDs.contains($0.value)
            }
        }
        let assignedWorkspaces = assignedWorkspaces(
            threadIDs: Set(historicalRows.map(\.threadID)),
            configurationIDsByThreadID: workspaceConfigurationIDsByThreadID,
            configurations: workspaceConfigurations,
            parentThreadIDsByChildThreadID: resolvedParentThreadIDs
        )
        let replyAttribution = ThreadReplyAttributionResolver(
            parentThreadIDsByChildThreadID: resolvedParentThreadIDs,
            childCreatedAtMillisecondsByThreadID: childCreatedAtMilliseconds,
            lifecycleRows: lifecycleRows,
            spawnActivities: try store.spawnActivities(toMilliseconds: end, channel: channel)
        )
        let turnLifecycleFacts = makeTurnLifecycleFacts(
            from: lifecycleRows,
            replyAttribution: replyAttribution,
            threadTitlesByThreadID: threadTitlesByThreadID,
            activeTurnKeys: Set(sessions.compactMap { session in
                guard session.activity == .running,
                      let activeTurnID = session.activeTurnID,
                      !activeTurnID.isEmpty else { return nil }
                return ThreadTurnKey(threadID: session.threadID, turnID: activeTurnID)
            })
        )
        let directReplyAttribution = ThreadReplyAttributionResolver(
            parentThreadIDsByChildThreadID: [:],
            childCreatedAtMillisecondsByThreadID: [:],
            lifecycleRows: [],
            spawnActivities: []
        )
        let directTurnLifecycleFacts = makeTurnLifecycleFacts(
            from: lifecycleRows,
            replyAttribution: directReplyAttribution,
            threadTitlesByThreadID: threadTitlesByThreadID,
            activeTurnKeys: Set(sessions.compactMap { session in
                guard session.activity == .running,
                      let turnID = session.activeTurnID, !turnID.isEmpty else { return nil }
                return ThreadTurnKey(threadID: session.threadID, turnID: turnID)
            })
        )
        let sessionLastMessageTimes = sessions.reduce(into: [String: Int64]()) {
            result, session in
            if let updatedAtMilliseconds = session.updatedAtMilliseconds {
                result[session.threadID] = updatedAtMilliseconds
            }
        }

        let subscriptionCycle = firstSubscriptionDate.flatMap {
            SubscriptionCycleCalculator.cycle(
                containing: now,
                firstSubscribedAt: $0,
                calendar: calendar
            )
        }
        let quotaHistory = !channel.includes(.codex) ? [] : try store.quotaHistory().filter {
            $0.observation.observedAtMilliseconds <= nowMilliseconds
        }
        let codexTrendRows = !channel.includes(.codex) ? [] : historicalRows.filter { $0.provider == .codex }
        let quotaAnalysis = DailyQuotaCalculator.calculate(
            events: quotaHistory,
            tokens: codexTrendRows.map { ($0.observedAtMilliseconds, Double($0.totalTokens)) },
            calendar: resolvedUsageCalendar
        )
        let consumption = quotaAnalysis.consumption
        var subscriptionRows: [StoredUsageQueryRow] = []
        var periods = try [
            period(id: "today", title: "今日", rows: todayRows, consumption: consumption.total(from: todayStart)),
            period(id: "sevenDays", title: "7 日", rows: sevenDayRows, consumption: consumption.total(from: sevenDayStart)),
            period(id: "thirtyDays", title: "30 日", rows: thirtyDayRows, consumption: consumption.total(from: thirtyDayStart)),
            period(id: "allTime", title: "累计", rows: allRows, consumption: consumption.total())
        ]
        if let subscriptionCycle {
            let subscriptionStart = milliseconds(for: subscriptionCycle.start)
            subscriptionRows = historicalRows.filter { $0.observedAtMilliseconds >= subscriptionStart }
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
        let quotaResult = !channel.includes(.codex)
            ? (quotas: [QuotaSnapshot](), issues: [DashboardIssue]())
            : try quotas(now: now, calendar: calendar)
        let quotaSnapshots = quotaResult.quotas
            + (channel.includes(.antigravity) ? antigravityQuotas.filter { $0.provider == .antigravity } : [])
        let activityRankings = ActivityRankingSnapshot(
            today: try activityRanking(
                fromMilliseconds: milliseconds(for: todayStart),
                toMilliseconds: end, channel: channel
            ),
            sevenDays: try activityRanking(
                fromMilliseconds: milliseconds(for: sevenDayStart),
                toMilliseconds: end, channel: channel
            ),
            thirtyDays: try activityRanking(
                fromMilliseconds: milliseconds(for: thirtyDayStart),
                toMilliseconds: end, channel: channel
            ),
            allTime: try activityRanking(fromMilliseconds: nil, toMilliseconds: end, channel: channel)
        )
        let workspaceTrendDayStarts = try (0..<7).map { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: sevenDayStart) else {
                throw DashboardQueryError.invalidCalendarBoundary
            }
            return milliseconds(for: day)
        }
        // Workspace and reply views need per-reply totals, rather than each
        // individual usage event. Keep every period boundary separate so that
        // rolling windows and a subscription starting mid-day remain exact.
        var workspaceBoundaries = workspaceTrendDayStarts + [thirtyDayStartMilliseconds]
        if let subscriptionCycle {
            workspaceBoundaries.append(milliseconds(for: subscriptionCycle.start))
        }
        let workspaceRows = try rollupWorkspaceRows(historicalRows, boundaries: workspaceBoundaries)
        let workspaceTodayRows = workspaceRows.filter { $0.observedAtMilliseconds >= todayStartMilliseconds }
        let workspaceSevenDayRows = workspaceRows.filter { $0.observedAtMilliseconds >= sevenDayStartMilliseconds }
        let workspaceThirtyDayRows = workspaceRows.filter { $0.observedAtMilliseconds >= thirtyDayStartMilliseconds }
        let workspaceUsage = WorkspaceUsageSnapshot(
            today: try workspaceRanking(
                from: workspaceTodayRows,
                trendRows: workspaceSevenDayRows,
                trendDayStarts: workspaceTrendDayStarts,
                calendar: calendar,
                sessionLastMessageTimes: sessionLastMessageTimes,
                sourceKindsByThread: sourceKindsByThread,
                threadTitlesByThreadID: threadTitlesByThreadID,
                replyAttribution: replyAttribution,
                turnLifecycleFacts: turnLifecycleFacts,
                directTurnLifecycleFacts: directTurnLifecycleFacts,
                worktimeFromMilliseconds: milliseconds(for: todayStart),
                worktimeToMilliseconds: nowMilliseconds,
                workspaceAliases: workspaceAliases,
                workspaceConfigurations: workspaceConfigurations,
                assignedWorkspaces: assignedWorkspaces,
                activityCounts: activityCounts,
                activityWindow: .today
            ),
            sevenDays: try workspaceRanking(
                from: workspaceSevenDayRows,
                trendRows: workspaceSevenDayRows,
                trendDayStarts: workspaceTrendDayStarts,
                calendar: calendar,
                sessionLastMessageTimes: sessionLastMessageTimes,
                sourceKindsByThread: sourceKindsByThread,
                threadTitlesByThreadID: threadTitlesByThreadID,
                replyAttribution: replyAttribution,
                turnLifecycleFacts: turnLifecycleFacts,
                directTurnLifecycleFacts: directTurnLifecycleFacts,
                worktimeFromMilliseconds: milliseconds(for: sevenDayStart),
                worktimeToMilliseconds: nowMilliseconds,
                workspaceAliases: workspaceAliases,
                workspaceConfigurations: workspaceConfigurations,
                assignedWorkspaces: assignedWorkspaces,
                activityCounts: activityCounts,
                activityWindow: .sevenDays
            ),
            thirtyDays: try workspaceRanking(
                from: workspaceThirtyDayRows,
                trendRows: workspaceSevenDayRows,
                trendDayStarts: workspaceTrendDayStarts,
                calendar: calendar,
                sessionLastMessageTimes: sessionLastMessageTimes,
                sourceKindsByThread: sourceKindsByThread,
                threadTitlesByThreadID: threadTitlesByThreadID,
                replyAttribution: replyAttribution,
                turnLifecycleFacts: turnLifecycleFacts,
                directTurnLifecycleFacts: directTurnLifecycleFacts,
                worktimeFromMilliseconds: milliseconds(for: thirtyDayStart),
                worktimeToMilliseconds: nowMilliseconds,
                workspaceAliases: workspaceAliases,
                workspaceConfigurations: workspaceConfigurations,
                assignedWorkspaces: assignedWorkspaces,
                activityCounts: activityCounts,
                activityWindow: .thirtyDays
            ),
            allTime: try workspaceRanking(
                from: workspaceRows,
                trendRows: workspaceSevenDayRows,
                trendDayStarts: workspaceTrendDayStarts,
                calendar: calendar,
                sessionLastMessageTimes: sessionLastMessageTimes,
                sourceKindsByThread: sourceKindsByThread,
                threadTitlesByThreadID: threadTitlesByThreadID,
                replyAttribution: replyAttribution,
                turnLifecycleFacts: turnLifecycleFacts,
                directTurnLifecycleFacts: directTurnLifecycleFacts,
                worktimeFromMilliseconds: nil,
                worktimeToMilliseconds: nowMilliseconds,
                workspaceAliases: workspaceAliases,
                workspaceConfigurations: workspaceConfigurations,
                assignedWorkspaces: assignedWorkspaces,
                activityCounts: activityCounts,
                activityWindow: .allTime
            )
        )
        var worktimeByPeriodID: [String: Int64] = [
            "today": workspaceUsage.today.totalAIWorktimeMilliseconds,
            "sevenDays": workspaceUsage.sevenDays.totalAIWorktimeMilliseconds,
            "thirtyDays": workspaceUsage.thirtyDays.totalAIWorktimeMilliseconds,
            "allTime": workspaceUsage.allTime.totalAIWorktimeMilliseconds
        ]
        if let subscriptionCycle {
            let cycleStart = milliseconds(for: subscriptionCycle.start)
            let subscriptionRanking = try workspaceRanking(
                from: workspaceRows.filter { $0.observedAtMilliseconds >= cycleStart },
                trendRows: [],
                trendDayStarts: [],
                calendar: calendar,
                sessionLastMessageTimes: sessionLastMessageTimes,
                sourceKindsByThread: sourceKindsByThread,
                threadTitlesByThreadID: threadTitlesByThreadID,
                replyAttribution: replyAttribution,
                turnLifecycleFacts: turnLifecycleFacts,
                directTurnLifecycleFacts: directTurnLifecycleFacts,
                worktimeFromMilliseconds: cycleStart,
                worktimeToMilliseconds: nowMilliseconds,
                workspaceAliases: workspaceAliases,
                workspaceConfigurations: workspaceConfigurations,
                assignedWorkspaces: assignedWorkspaces,
                activityCounts: [],
                activityWindow: .allTime
            )
            worktimeByPeriodID["subscriptionCycle"] = subscriptionRanking.totalAIWorktimeMilliseconds
        }
        for index in periods.indices {
            periods[index].aiWorktimeMilliseconds = worktimeByPeriodID[periods[index].id] ?? 0
        }
        let modelUsage = ModelUsageSnapshot(
            today: try modelRanking(from: todayRows),
            sevenDays: try modelRanking(from: sevenDayRows),
            thirtyDays: try modelRanking(from: thirtyDayRows),
            subscriptionCycle: try modelRanking(from: subscriptionRows),
            allTime: try modelRanking(from: historicalRows)
        )

        let quotaChartHistory = QuotaHistorySnapshot.make(events: quotaHistory, usageRows: codexTrendRows, now: now)
        return DashboardSnapshot(
            planName: channel.includes(.codex)
                ? resolvedPlanName(from: allRows.filter { $0.provider == .codex })
                : (try store.latestExplicitCodexPlan() ?? .free).displayName,
            updatedText: "刚刚刷新",
            periods: periods,
            subscriptionCycle: subscriptionCycle,
            quotas: quotaSnapshots,
            quotaHistory: quotaChartHistory,
            rollingSevenDayQuotaConsumption: consumption.total(from: quotaChartHistory.start),
            outputTokenRate: try latestReplyOutputRate(
                from: historicalRows,
                lifecycleFacts: turnLifecycleFacts,
                replyAttribution: replyAttribution,
                threadTitlesByThreadID: threadTitlesByThreadID
            ),
            models: try models(from: sevenDayRows),
            dailyUsage: try dailyUsage(
                from: trendRows,
                quotaDays: quotaAnalysis.days,
                consumption: consumption,
                minimumStart: usageThirtyDayStart,
                through: usageTodayStart,
                calendar: resolvedUsageCalendar
            ),
            subscriptionCycleUsage: try subscriptionCycleUsage(
                from: historicalRows,
                consumption: consumption,
                firstSubscribedAt: firstSubscriptionDate,
                through: now,
                calendar: calendar
            ),
            activityRankings: activityRankings,
            workspaceUsage: workspaceUsage,
            modelUsage: modelUsage,
            issues: quotaResult.issues,
            providerUsage: try providerSummaries(today: todayRows, sevenDays: sevenDayRows,
                thirtyDays: thirtyDayRows, subscription: subscriptionCycle == nil ? nil : subscriptionRows,
                allTime: allRows),
            channel: channel,
            antigravityPlanInference: antigravityPlanInference
        )
    }

    private func providerSummaries(today: [StoredUsageQueryRow], sevenDays: [StoredUsageQueryRow],
                                   thirtyDays: [StoredUsageQueryRow], subscription: [StoredUsageQueryRow]?,
                                   allTime: [StoredUsageQueryRow]) throws -> [ProviderUsageSummary] {
        try [UsageProvider.codex, .antigravity].compactMap { provider in
            let all = allTime.filter { $0.provider == provider }
            guard !all.isEmpty else { return nil }
            func total(_ rows: [StoredUsageQueryRow]) throws -> Int {
                var sum: Int64 = 0
                for row in rows where row.provider == provider {
                    sum = try checkedAdd(sum, row.totalTokens, context: "provider.total")
                }
                return Int(clamping: sum)
            }
            let pricing = try modelRanking(from: all)
            return try ProviderUsageSummary(provider: provider, todayTokens: total(today),
                sevenDayTokens: total(sevenDays), thirtyDayTokens: total(thirtyDays),
                subscriptionCycleTokens: subscription.map { try total($0) }, allTimeTokens: pricing.totalTokens,
                estimatedCostUSD: pricing.estimatedCostUSD,
                referencePricedModelCount: pricing.referencePricedModelCount)
        }
    }

    private func modelRanking(from rows: [StoredUsageQueryRow]) throws -> ModelUsageRanking {
        var totals: [String: UsageAggregate] = [:]
        var overall: Int64 = 0
        for row in rows {
            var aggregate = totals[row.model, default: UsageAggregate()]
            try aggregate.add(row, context: "model.\(row.model)")
            totals[row.model] = aggregate
            overall = try checkedAdd(overall, row.totalTokens, context: "models.total")
        }
        return modelRanking(from: totals, overall: overall)
    }

    private func modelRanking(from totals: [String: UsageAggregate], overall: Int64) -> ModelUsageRanking {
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

    private func rollupWorkspaceRows(
        _ rows: [StoredUsageQueryRow],
        boundaries: [Int64]
    ) throws -> [StoredUsageQueryRow] {
        let starts = Array(Set(boundaries)).sorted()
        var nextBoundary = 0
        var positions: [WorkspaceRollupKey: Int] = [:]
        var rollups: [WorkspaceUsageRollup] = []
        // usageEvents() returns rows in timestamp order, so each boundary is crossed once.
        for row in rows {
            while nextBoundary < starts.count && row.observedAtMilliseconds >= starts[nextBoundary] {
                nextBoundary += 1
            }
            let key = WorkspaceRollupKey(row: row, partition: nextBoundary)
            if let position = positions[key] {
                try rollups[position].add(row)
            } else {
                positions[key] = rollups.count
                rollups.append(try WorkspaceUsageRollup(row: row))
            }
        }
        return rollups.map(\.row)
    }

    private func workspaceRanking(
        from rows: [StoredUsageQueryRow],
        trendRows: [StoredUsageQueryRow],
        trendDayStarts: [Int64],
        calendar: Calendar,
        sessionLastMessageTimes: [String: Int64],
        sourceKindsByThread: [String: CodexSourceKind],
        threadTitlesByThreadID: [String: String],
        replyAttribution: ThreadReplyAttributionResolver,
        turnLifecycleFacts: [ThreadTurnKey: TurnLifecycleFact],
        directTurnLifecycleFacts: [ThreadTurnKey: TurnLifecycleFact]? = nil,
        worktimeFromMilliseconds: Int64?,
        worktimeToMilliseconds: Int64,
        workspaceAliases: [WorkspaceUsageKey: WorkspaceUsageKey],
        workspaceConfigurations: [String: StoredWorkspaceConfiguration],
        assignedWorkspaces: [String: WorkspaceUsageKey],
        activityCounts: [StoredDashboardActivityCount],
        activityWindow: DashboardActivityWindow
    ) throws -> WorkspaceUsageRanking {
        // A separate projection preserves each agent's own replies and lifecycle.
        // These rows are for drill-down only and never added to project totals.
        var subagentsByWorkspaceAndRoot: [String: [String: [ProjectConversationUsage]]] = [:]
        if let directTurnLifecycleFacts {
            let childRows = rows.filter {
                replyAttribution.rootThreadID(for: $0.threadID) != $0.threadID
                    && ProjectConversationUsage.isIncludedInTaskMetrics(
                        displayTitle: threadTitlesByThreadID[$0.threadID]
                    )
            }
            if !childRows.isEmpty {
                let directAttribution = ThreadReplyAttributionResolver(
                    parentThreadIDsByChildThreadID: [:],
                    childCreatedAtMillisecondsByThreadID: [:],
                    lifecycleRows: [],
                    spawnActivities: []
                )
                let childRanking = try workspaceRanking(
                    from: childRows,
                    trendRows: [],
                    trendDayStarts: [],
                    calendar: calendar,
                    sessionLastMessageTimes: sessionLastMessageTimes,
                    sourceKindsByThread: sourceKindsByThread,
                    threadTitlesByThreadID: threadTitlesByThreadID,
                    replyAttribution: directAttribution,
                    turnLifecycleFacts: directTurnLifecycleFacts,
                    worktimeFromMilliseconds: worktimeFromMilliseconds,
                    worktimeToMilliseconds: worktimeToMilliseconds,
                    workspaceAliases: workspaceAliases,
                    workspaceConfigurations: workspaceConfigurations,
                    assignedWorkspaces: assignedWorkspaces,
                    activityCounts: activityCounts,
                    activityWindow: activityWindow
                )
                let rootByChildID = childRows.reduce(into: [String: String]()) { result, row in
                    result[ThreadDisplayIdentifier.make(from: row.threadID)] =
                        replyAttribution.rootThreadID(for: row.threadID)
                }
                for entry in childRanking.entries {
                    for agent in entry.visibleConversations {
                        guard let rootID = rootByChildID[agent.id] else { continue }
                        subagentsByWorkspaceAndRoot[entry.id, default: [:]][rootID, default: []]
                            .append(agent)
                    }
                }
            }
        }
        let turnActivityFacts = makeTurnActivityFacts(
            from: activityCounts,
            window: activityWindow,
            replyAttribution: replyAttribution,
            threadTitlesByThreadID: threadTitlesByThreadID
        )
        var identityGraph = ProjectUsageIdentityGraph()
        for row in rows + trendRows {
            let pathNode = ProjectUsageIdentityNode(
                name: row.project.name,
                identity: "path:\(row.project.id)"
            )
            identityGraph.add(pathNode)
            if let repositoryID = row.project.repositoryID {
                identityGraph.union(
                    pathNode,
                    ProjectUsageIdentityNode(
                        name: row.project.name,
                        identity: "repository:\(repositoryID)"
                    )
                )
            }
        }

        var replyWorkspaceCandidates: [
            ThreadTurnKey: [WorkspaceUsageKey: ReplyWorkspaceOwnershipCandidate]
        ] = [:]
        for row in rows {
            guard
                ProjectConversationUsage.isIncludedInTaskMetrics(
                    displayTitle: threadTitlesByThreadID[row.threadID]
                ),
                let turnID = row.turnID,
                !turnID.isEmpty
            else { continue }

            let rawWorkspaceKey = WorkspaceUsageKey(identity: row.workspace)
            let workspaceKey = assignedWorkspaces[row.threadID]
                ?? workspaceAliases[rawWorkspaceKey] ?? rawWorkspaceKey
            let sourceKey = ThreadTurnKey(threadID: row.threadID, turnID: turnID)
            let replyKey = resolvedReplyKey(
                threadID: row.threadID,
                turnID: turnID,
                replyAttribution: replyAttribution,
                threadTitlesByThreadID: threadTitlesByThreadID
            )
            var candidate = replyWorkspaceCandidates[replyKey]?[workspaceKey]
                ?? ReplyWorkspaceOwnershipCandidate(tokens: 0, containsRootUsage: false)
            candidate.tokens = try checkedAdd(
                candidate.tokens,
                row.totalTokens,
                context: "workspace.reply.owner"
            )
            candidate.containsRootUsage = candidate.containsRootUsage || sourceKey == replyKey
            replyWorkspaceCandidates[replyKey, default: [:]][workspaceKey] = candidate
        }
        let replyWorkspaceOwners = replyWorkspaceCandidates.compactMapValues { candidates in
            candidates.max { left, right in
                if left.value.containsRootUsage != right.value.containsRootUsage {
                    return !left.value.containsRootUsage && right.value.containsRootUsage
                }
                if left.value.tokens != right.value.tokens {
                    return left.value.tokens < right.value.tokens
                }
                if left.key.id != right.key.id { return left.key.id > right.key.id }
                return left.key.name > right.key.name
            }?.key
        }

        var workspaceTotals: [WorkspaceUsageKey: Int64] = [:]
        var projectTotals: [WorkspaceUsageKey: [ProjectUsageIdentityNode: ProjectUsageAccumulator]] = [:]
        var projectThreads: [WorkspaceUsageKey: [ProjectUsageIdentityNode: Set<String>]] = [:]
        var projectTurns: [WorkspaceUsageKey: [ProjectUsageIdentityNode: Set<ThreadTurnKey>]] = [:]
        var projectLastActivity: [WorkspaceUsageKey: [ProjectUsageIdentityNode: Int64]] = [:]
        var conversationTotals: [WorkspaceUsageKey: [String: ProjectConversationUsageAccumulator]] = [:]
        var dailyTotals: [WorkspaceUsageKey: [Int64: Int64]] = [:]
        var overall: Int64 = 0
        for row in rows {
            let rawWorkspaceKey = WorkspaceUsageKey(identity: row.workspace)
            let workspaceKey = assignedWorkspaces[row.threadID]
                ?? workspaceAliases[rawWorkspaceKey] ?? rawWorkspaceKey
            let pathNode = ProjectUsageIdentityNode(
                name: row.project.name,
                identity: "path:\(row.project.id)"
            )
            let projectKey = identityGraph.root(of: pathNode)
            workspaceTotals[workspaceKey] = try checkedAdd(
                workspaceTotals[workspaceKey] ?? 0,
                row.totalTokens,
                context: "workspace.total"
            )
            let current = projectTotals[workspaceKey]?[projectKey] ?? ProjectUsageAccumulator(
                representativePathID: row.project.id,
                tokens: 0
            )
            projectTotals[workspaceKey, default: [:]][projectKey] = ProjectUsageAccumulator(
                representativePathID: min(current.representativePathID, row.project.id),
                tokens: try checkedAdd(current.tokens, row.totalTokens, context: "workspace.project.total")
            )
            let isIncludedInTaskMetrics = ProjectConversationUsage.isIncludedInTaskMetrics(
                displayTitle: threadTitlesByThreadID[row.threadID]
            )
            let taskThreadID = isIncludedInTaskMetrics
                ? replyAttribution.rootThreadID(for: row.threadID)
                : row.threadID
            if isIncludedInTaskMetrics {
                projectThreads[workspaceKey, default: [:]][projectKey, default: []].insert(
                    taskThreadID
                )
                if let turnID = row.turnID, !turnID.isEmpty {
                    let turnKey = resolvedReplyKey(
                        threadID: row.threadID,
                        turnID: turnID,
                        replyAttribution: replyAttribution,
                        threadTitlesByThreadID: threadTitlesByThreadID
                    )
                    projectTurns[workspaceKey, default: [:]][projectKey, default: []].insert(
                        turnKey
                    )
                }
                let activityAt = sessionLastMessageTimes[row.threadID] ?? row.observedAtMilliseconds
                projectLastActivity[workspaceKey, default: [:]][projectKey] = max(
                    projectLastActivity[workspaceKey]?[projectKey] ?? Int64.min,
                    activityAt
                )
            }
            // Remove the value while mutating its nested replies. Keeping a copy in
            // the dictionary forces a copy of every reply on each usage event.
            var updatedConversation = conversationTotals[workspaceKey, default: [:]]
                .removeValue(forKey: taskThreadID) ?? ProjectConversationUsageAccumulator(
                    tokens: 0,
                    lastMessageAtMilliseconds: sessionLastMessageTimes[row.threadID]
                        ?? row.observedAtMilliseconds,
                    unattributedTokens: 0,
                    replies: [:]
                )
            updatedConversation.tokens = try checkedAdd(
                updatedConversation.tokens,
                row.totalTokens,
                context: "workspace.conversation.total"
            )
            updatedConversation.lastMessageAtMilliseconds = max(
                updatedConversation.lastMessageAtMilliseconds,
                sessionLastMessageTimes[row.threadID] ?? row.observedAtMilliseconds
            )
            if let turnID = row.turnID, !turnID.isEmpty {
                let replyKey = resolvedReplyKey(
                    threadID: row.threadID,
                    turnID: turnID,
                    replyAttribution: replyAttribution,
                    threadTitlesByThreadID: threadTitlesByThreadID
                )
                var reply = updatedConversation.replies.removeValue(forKey: replyKey.turnID)
                    ?? ProjectReplyUsageAccumulator(
                        modelCalls: [],
                        modelUsage: [:],
                        uncachedInputTokens: 0,
                        cachedInputTokens: 0,
                        visibleOutputTokens: 0,
                        reasoningTokens: 0,
                        totalTokens: 0,
                        lastUsageAtMilliseconds: row.observedAtMilliseconds
                    )
                if row.threadID != replyKey.threadID {
                    reply.subagentThreadIDs.insert(row.threadID)
                }
                if !row.model.isEmpty {
                    reply.modelCalls.insert(ProjectReplyModelCallKey(
                        threadID: row.threadID,
                        turnID: turnID,
                        model: row.model
                    ))
                    var modelAggregate = reply.modelUsage[row.model, default: UsageAggregate()]
                    try modelAggregate.add(
                        row,
                        context: "workspace.reply.model.\(row.model)"
                    )
                    reply.modelUsage[row.model] = modelAggregate
                }
                reply.uncachedInputTokens = try checkedAdd(
                    reply.uncachedInputTokens,
                    row.uncachedInputTokens,
                    context: "workspace.reply.uncachedInput"
                )
                reply.cachedInputTokens = try checkedAdd(
                    reply.cachedInputTokens,
                    row.cachedInputTokens,
                    context: "workspace.reply.cachedInput"
                )
                reply.visibleOutputTokens = try checkedAdd(
                    reply.visibleOutputTokens,
                    row.visibleOutputTokens,
                    context: "workspace.reply.visibleOutput"
                )
                reply.reasoningTokens = try checkedAdd(
                    reply.reasoningTokens,
                    row.reasoningTokens,
                    context: "workspace.reply.reasoning"
                )
                reply.totalTokens = try checkedAdd(
                    reply.totalTokens,
                    row.totalTokens,
                    context: "workspace.reply.total"
                )
                reply.lastUsageAtMilliseconds = max(
                    reply.lastUsageAtMilliseconds,
                    row.observedAtMilliseconds
                )
                updatedConversation.replies[replyKey.turnID] = reply
            } else {
                updatedConversation.unattributedTokens = try checkedAdd(
                    updatedConversation.unattributedTokens,
                    row.totalTokens,
                    context: "workspace.conversation.unattributed"
                )
            }
            conversationTotals[workspaceKey, default: [:]][taskThreadID] = updatedConversation
            overall = try checkedAdd(overall, row.totalTokens, context: "workspaces.total")
        }

        for row in trendRows {
            let rawWorkspaceKey = WorkspaceUsageKey(identity: row.workspace)
            let workspaceKey = assignedWorkspaces[row.threadID]
                ?? workspaceAliases[rawWorkspaceKey] ?? rawWorkspaceKey
            let observedDate = Date(
                timeIntervalSince1970: TimeInterval(row.observedAtMilliseconds) / 1_000
            )
            let dayStart = milliseconds(for: calendar.startOfDay(for: observedDate))
            let current = dailyTotals[workspaceKey]?[dayStart] ?? 0
            dailyTotals[workspaceKey, default: [:]][dayStart] = try checkedAdd(
                current,
                row.totalTokens,
                context: "workspace.daily"
            )
        }
        guard overall > 0 else { return .empty }

        let ordered = workspaceTotals.map { key, tokens in
            (key: key, tokens: tokens)
        }.sorted { left, right in
            if left.tokens != right.tokens { return left.tokens > right.tokens }
            if left.key.name != right.key.name { return left.key.name < right.key.name }
            return left.key.id < right.key.id
        }
        let entries = ordered.map { entry in
            let projects = (projectTotals[entry.key] ?? [:]).map { projectKey, aggregate in
                WorkspaceProjectUsageEntry(
                    id: aggregate.representativePathID,
                    name: projectKey.name,
                    tokens: Int(clamping: aggregate.tokens),
                    share: min(max(Double(aggregate.tokens) / Double(entry.tokens), 0), 1),
                    conversationCount: projectThreads[entry.key]?[projectKey]?.count ?? 0,
                    replyCount: projectTurns[entry.key]?[projectKey]?.count ?? 0,
                    lastActivityAtMilliseconds: projectLastActivity[entry.key]?[projectKey]
                )
            }.sorted { left, right in
                if left.tokens != right.tokens { return left.tokens > right.tokens }
                if left.name != right.name { return left.name < right.name }
                return left.id < right.id
            }
            let conversations = (conversationTotals[entry.key] ?? [:]).map {
                threadID, aggregate in
                let replies = aggregate.replies.map { turnID, usage in
                    let turnKey = ThreadTurnKey(threadID: threadID, turnID: turnID)
                    let lifecycle = turnLifecycleFacts[turnKey]
                    let activity = turnActivityFacts[turnKey]
                    let costEstimate = replyCostEstimate(from: usage.modelUsage)
                    let worktime = replyWorkspaceOwners[turnKey] == entry.key
                        ? aiWorktimeMilliseconds(
                            from: lifecycle,
                            fromMilliseconds: worktimeFromMilliseconds,
                            toMilliseconds: worktimeToMilliseconds
                        )
                        : 0
                    return ProjectReplyUsage(
                        id: turnID,
                        status: lifecycle?.status ?? .unknown,
                        modelCalls: modelCalls(from: usage.modelCalls),
                        uncachedInputTokens: Int(clamping: usage.uncachedInputTokens),
                        cachedInputTokens: Int(clamping: usage.cachedInputTokens),
                        visibleOutputTokens: Int(clamping: usage.visibleOutputTokens),
                        reasoningTokens: Int(clamping: usage.reasoningTokens),
                        totalTokens: Int(clamping: usage.totalTokens),
                        estimatedCostBreakdown: costEstimate.breakdown,
                        unpricedModelCount: costEstimate.unpricedModelCount,
                        referencePricedModelCount: costEstimate.referencePricedModelCount,
                        startedAtMilliseconds: lifecycle?.startedAtMilliseconds,
                        endedAtMilliseconds: lifecycle?.endedAtMilliseconds,
                        aiWorktimeMilliseconds: worktime,
                        lastUsageAtMilliseconds: usage.lastUsageAtMilliseconds,
                        skillCalls: activity?.skills ?? [],
                        toolCalls: activity?.tools ?? [],
                        subagentCount: usage.subagentThreadIDs.count,
                        traceThreadID: threadID
                    )
                }.sorted { left, right in
                    if left.displayAtMilliseconds != right.displayAtMilliseconds {
                        return left.displayAtMilliseconds > right.displayAtMilliseconds
                    }
                    return left.id < right.id
                }
                return ProjectConversationUsage(
                    shortThreadID: ThreadDisplayIdentifier.make(from: threadID),
                    displayTitle: threadTitlesByThreadID[threadID],
                    tokens: Int(clamping: aggregate.tokens),
                    lastMessageAtMilliseconds: aggregate.lastMessageAtMilliseconds,
                    replies: replies,
                    unattributedTokens: Int(clamping: aggregate.unattributedTokens),
                    subagents: subagentsByWorkspaceAndRoot[entry.key.id]?[threadID] ?? [],
                    sourceKind: sourceKindsByThread[threadID] ?? .unknown
                )
            }
            return WorkspaceUsageEntry(
                id: entry.key.id,
                name: entry.key.name,
                rootCount: entry.key.rootCount,
                isInferred: entry.key.isInferred,
                tokens: Int(clamping: entry.tokens),
                share: min(max(Double(entry.tokens) / Double(overall), 0), 1),
                projects: projects,
                conversations: ProjectConversationSortOrder.defaultOrder.sorted(conversations),
                dailyUsage: trendDayStarts.map { dayStart in
                    ProjectDailyUsage(
                        dayStartMilliseconds: dayStart,
                        tokens: Int(clamping: dailyTotals[entry.key]?[dayStart] ?? 0)
                    )
                },
                configuredDirectories: workspaceConfigurations[entry.key.id]?.directories ?? []
            )
        }
        return WorkspaceUsageRanking(
            entries: entries,
            totalTokens: Int(clamping: overall),
            workspaceCount: entries.count,
            projectCount: entries.reduce(0) { $0 + $1.directories.count }
        )
    }

    private func assignedWorkspaces(
        threadIDs: Set<String>,
        configurationIDsByThreadID: [String: String],
        configurations: [String: StoredWorkspaceConfiguration],
        parentThreadIDsByChildThreadID: [String: String]
    ) -> [String: WorkspaceUsageKey] {
        var result: [String: WorkspaceUsageKey] = [:]
        for threadID in threadIDs {
            var current = threadID
            var visited: Set<String> = []
            while visited.insert(current).inserted {
                if let configurationID = configurationIDsByThreadID[current] {
                    if let configuration = configurations[configurationID] {
                        result[threadID] = WorkspaceUsageKey(identity: configuration.identity)
                    }
                    break
                }
                guard let parent = parentThreadIDsByChildThreadID[current] else { break }
                current = parent
            }
        }
        return result
    }

    private func makeWorkspaceUsageAliases(
        from rows: [StoredUsageQueryRow],
        explicitAliases: [String: String],
        catalog: [String: WorkspaceIdentity],
        configurations: [String: StoredWorkspaceConfiguration],
        configurationBindings: [String: String]
    ) -> [WorkspaceUsageKey: WorkspaceUsageKey] {
        var graph = WorkspaceUsageIdentityGraph()
        var resolvedKeys: [WorkspaceUsageKey: WorkspaceUsageKey] = [:]
        for row in rows {
            let configurationID = configurationBindings[row.workspace.id] ?? row.workspace.id
            let configuration = configurations[configurationID]
            let workspace = configuration?.identity ?? catalog[row.workspace.id] ?? row.workspace
            resolvedKeys[WorkspaceUsageKey(identity: row.workspace)] = WorkspaceUsageKey(identity: workspace)
            graph.add(row, workspace: workspace, mergeByDirectory: configuration == nil)
        }
        for sourceWorkspaceID in explicitAliases.keys.sorted() {
            guard let targetWorkspaceID = resolvedWorkspaceAliasTarget(
                for: sourceWorkspaceID,
                aliases: explicitAliases
            ) else { continue }
            let sourceID = configurationBindings[sourceWorkspaceID] ?? sourceWorkspaceID
            let targetID = configurationBindings[targetWorkspaceID] ?? targetWorkspaceID
            if let target = configurations[targetID]?.identity ?? catalog[targetID] {
                graph.add(identity: target)
            }
            graph.merge(sourceWorkspaceID: sourceID, into: targetID)
        }
        let aliases = graph.canonicalAliases()
        var result = resolvedKeys.mapValues { aliases[$0] ?? $0 }
        var confirmedByPath: [String: Set<WorkspaceUsageKey>] = [:]
        var confirmedByRepository: [String: Set<WorkspaceUsageKey>] = [:]
        for row in rows where !row.workspace.isInferred {
            guard let target = result[WorkspaceUsageKey(identity: row.workspace)],
                  target.id != WorkspaceIdentity.unknown.id else { continue }
            confirmedByPath[row.project.id, default: []].insert(target)
            if let repositoryID = row.project.repositoryID {
                confirmedByRepository[repositoryID, default: []].insert(target)
            }
        }
        for row in rows where row.workspace.isInferred {
            let source = WorkspaceUsageKey(identity: row.workspace)
            guard explicitAliases[source.id] == nil else { continue }
            let configured = configurations.values.filter {
                $0.directories.contains { $0.id == row.project.id }
            }
            let singleton = configured.filter { $0.directories.count == 1 }
            let preferred = singleton.isEmpty ? configured : singleton
            let candidates: Set<WorkspaceUsageKey>
            if !preferred.isEmpty {
                candidates = Set(preferred.map { WorkspaceUsageKey(identity: $0.identity) })
            } else if let paths = confirmedByPath[row.project.id], !paths.isEmpty {
                candidates = paths
            } else if let repositoryID = row.project.repositoryID {
                candidates = confirmedByRepository[repositoryID] ?? []
            } else {
                candidates = []
            }
            if candidates.count == 1, let target = candidates.first {
                result[source] = target
            } else {
                // Without an unambiguous owner, display the working directory itself.
                result[source] = WorkspaceUsageKey(identity: WorkspaceIdentity(
                    id: row.workspace.id, name: row.project.name, rootCount: 1
                ))
            }
        }
        return result
    }

    private func resolvedWorkspaceAliasTarget(
        for sourceWorkspaceID: String,
        aliases: [String: String]
    ) -> String? {
        var visited: Set<String> = [sourceWorkspaceID]
        var current = sourceWorkspaceID
        while let next = aliases[current] {
            guard visited.insert(next).inserted else { return nil }
            current = next
        }
        return current == sourceWorkspaceID ? nil : current
    }

    private func makeTurnLifecycleFacts(
        from rows: [StoredTurnLifecycleQueryRow],
        replyAttribution: ThreadReplyAttributionResolver,
        threadTitlesByThreadID: [String: String],
        activeTurnKeys: Set<ThreadTurnKey>
    ) -> [ThreadTurnKey: TurnLifecycleFact] {
        var facts: [ThreadTurnKey: TurnLifecycleFact] = [:]
        for row in rows {
            let sourceKey = ThreadTurnKey(threadID: row.threadID, turnID: row.turnID)
            let key = resolvedReplyKey(
                threadID: row.threadID,
                turnID: row.turnID,
                replyAttribution: replyAttribution,
                threadTitlesByThreadID: threadTitlesByThreadID
            )
            guard key == sourceKey else {
                continue
            }
            var fact = facts[key] ?? TurnLifecycleFact()
            switch row.kind {
            case .started:
                fact.startedAtMilliseconds = row.observedAtMilliseconds
                fact.endedAtMilliseconds = nil
                fact.openedAtMilliseconds = row.observedAtMilliseconds
                fact.status = .inProgress
            case .completed:
                fact.closeOpenInterval(at: row.observedAtMilliseconds)
                fact.status = .completed
                fact.endedAtMilliseconds = row.observedAtMilliseconds
            case .interrupted:
                fact.closeOpenInterval(at: row.observedAtMilliseconds)
                fact.status = .interrupted
                fact.endedAtMilliseconds = row.observedAtMilliseconds
            case .rolledBack:
                fact.closeOpenInterval(at: row.observedAtMilliseconds)
                fact.status = .rolledBack
                fact.endedAtMilliseconds = row.observedAtMilliseconds
            }
            facts[key] = fact
        }
        for key in Array(facts.keys) {
            guard facts[key]?.openedAtMilliseconds != nil,
                  !activeTurnKeys.contains(key) else { continue }
            facts[key]?.openedAtMilliseconds = nil
            facts[key]?.status = .unknown
        }
        return facts
    }

    private func makeTurnActivityFacts(
        from rows: [StoredDashboardActivityCount],
        window: DashboardActivityWindow,
        replyAttribution: ThreadReplyAttributionResolver,
        threadTitlesByThreadID: [String: String]
    ) -> [ThreadTurnKey: TurnActivityFact] {
        var counts: [ThreadTurnKey: TurnActivityCounts] = [:]
        for row in rows {
            let count = window.count(for: row)
            guard count > 0, let turnID = row.turnID, !turnID.isEmpty, !row.name.isEmpty else {
                continue
            }
            let key = resolvedReplyKey(
                threadID: row.threadID,
                turnID: turnID,
                replyAttribution: replyAttribution,
                threadTitlesByThreadID: threadTitlesByThreadID
            )
            switch row.kind {
            case .skill:
                counts[key, default: TurnActivityCounts()].skills[row.name, default: 0] += count
            case .tool:
                counts[key, default: TurnActivityCounts()].tools[row.name, default: 0] += count
            }
        }
        return counts.mapValues { turnCounts in
            TurnActivityFact(
                skills: activityCalls(from: turnCounts.skills),
                tools: activityCalls(from: turnCounts.tools)
            )
        }
    }

    private func resolvedReplyKey(
        threadID: String,
        turnID: String,
        replyAttribution: ThreadReplyAttributionResolver,
        threadTitlesByThreadID: [String: String]
    ) -> ThreadTurnKey {
        let rawKey = ThreadTurnKey(threadID: threadID, turnID: turnID)
        guard ProjectConversationUsage.isIncludedInTaskMetrics(
            displayTitle: threadTitlesByThreadID[threadID]
        ) else {
            return rawKey
        }
        return replyAttribution.rootReplyKey(for: rawKey)
    }

    private func activityCalls(from counts: [String: Int]) -> [ProjectReplyActivityCall] {
        counts.map { name, count in
            ProjectReplyActivityCall(name: name, count: count)
        }
        .sorted { left, right in
            if left.count != right.count { return left.count > right.count }
            return left.name.localizedCaseInsensitiveCompare(right.name) == .orderedAscending
        }
    }

    private func modelCalls(
        from calls: Set<ProjectReplyModelCallKey>
    ) -> [ProjectReplyActivityCall] {
        Dictionary(grouping: calls, by: \.model)
            .map { model, calls in
                ProjectReplyActivityCall(name: model, count: calls.count)
            }
            .sorted {
                $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
            }
    }

    private func activityRanking(
        fromMilliseconds: Int64?,
        toMilliseconds: Int64,
        channel: UsageChannel
    ) throws -> ActivityRanking {
        let skillCounts = try store.activityCounts(
            kind: .skill,
            fromMilliseconds: fromMilliseconds,
            toMilliseconds: toMilliseconds,
            limit: nil,
            channel: channel
        )
        return ActivityRanking(
            skills: try groupedSkillRanking(from: skillCounts),
            tools: try store.activityCounts(
                kind: .tool,
                fromMilliseconds: fromMilliseconds,
                toMilliseconds: toMilliseconds,
                limit: 20,
                channel: channel
            ).map {
                ActivityRankingEntry(name: $0.name, count: Int(clamping: $0.count))
            }
        )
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

    private func period(
        id: String,
        title: String,
        rows: [StoredUsageQueryRow],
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

    private func latestReplyOutputRate(
        from rows: [StoredUsageQueryRow],
        lifecycleFacts: [ThreadTurnKey: TurnLifecycleFact],
        replyAttribution: ThreadReplyAttributionResolver,
        threadTitlesByThreadID: [String: String]
    ) throws -> OutputTokenRate? {
        var totals: [ThreadTurnKey: Int64] = [:]
        for row in rows {
            guard let turnID = row.turnID, !turnID.isEmpty else { continue }
            let key = resolvedReplyKey(
                threadID: row.threadID, turnID: turnID,
                replyAttribution: replyAttribution,
                threadTitlesByThreadID: threadTitlesByThreadID
            )
            guard lifecycleFacts[key]?.status == .completed,
                  ProjectConversationUsage.isIncludedInTaskMetrics(
                    displayTitle: threadTitlesByThreadID[key.threadID]
                  ) else { continue }
            let outputTokens = try checkedAdd(
                row.visibleOutputTokens, row.reasoningTokens, context: "outputTokenRate.output"
            )
            totals[key] = try checkedAdd(
                totals[key, default: 0], outputTokens, context: "outputTokenRate.total"
            )
        }
        let candidates = totals.compactMap { key, total -> (ThreadTurnKey, OutputTokenRate)? in
            guard let fact = lifecycleFacts[key], let endedAt = fact.endedAtMilliseconds else { return nil }
            let duration = aiWorktimeMilliseconds(
                from: fact, fromMilliseconds: nil, toMilliseconds: endedAt
            )
            guard duration > 0 else { return nil }
            return (key, OutputTokenRate(
                outputTokens: total, durationMilliseconds: duration,
                measuredAt: Date(timeIntervalSince1970: Double(endedAt) / 1_000)
            ))
        }
        return candidates.sorted {
            if $0.1.measuredAt != $1.1.measuredAt { return $0.1.measuredAt > $1.1.measuredAt }
            if $0.0.threadID != $1.0.threadID { return $0.0.threadID < $1.0.threadID }
            return $0.0.turnID < $1.0.turnID
        }.first?.1
    }

    private func aiWorktimeMilliseconds(
        from fact: TurnLifecycleFact?,
        fromMilliseconds lowerBound: Int64?,
        toMilliseconds upperBound: Int64
    ) -> Int64 {
        guard let fact else { return 0 }
        var intervals = fact.closedIntervals
        if let openedAtMilliseconds = fact.openedAtMilliseconds {
            intervals.append(TurnLifecycleInterval(
                startedAtMilliseconds: openedAtMilliseconds,
                endedAtMilliseconds: upperBound
            ))
        }
        return intervals.reduce(into: Int64(0)) { total, interval in
            let duration = clippedDuration(
                of: interval,
                fromMilliseconds: lowerBound,
                toMilliseconds: upperBound
            )
            let (sum, overflow) = total.addingReportingOverflow(duration)
            total = overflow ? Int64.max : sum
        }
    }

    private func clippedDuration(
        of interval: TurnLifecycleInterval,
        fromMilliseconds lowerBound: Int64?,
        toMilliseconds upperBound: Int64
    ) -> Int64 {
        let startedAt = interval.startedAtMilliseconds
        let endedAt = interval.endedAtMilliseconds
        let intervalStart = max(startedAt, lowerBound ?? Int64.min)
        let intervalEnd = min(endedAt, upperBound)
        guard intervalEnd > intervalStart else { return 0 }

        let (duration, overflow) = intervalEnd.subtractingReportingOverflow(intervalStart)
        return overflow ? Int64.max : duration
    }

    private func models(from rows: [StoredUsageQueryRow]) throws -> [ModelUsage] {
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

    private func dailyUsage(
        from rows: [StoredUsageQueryRow],
        quotaDays: [Date: DailyQuotaStatistics],
        consumption: QuotaConsumptionHistory,
        minimumStart: Date,
        through endDay: Date,
        calendar: Calendar
    ) throws -> [DailyUsage] {
        guard !rows.isEmpty || !quotaDays.isEmpty || consumption.firstDate != nil else { return [] }

        var totals: [Date: UsageAggregate] = [:]
        var rowsByDay: [Date: [StoredUsageQueryRow]] = [:]
        var earliestDay = min(minimumStart, quotaDays.keys.min() ?? minimumStart)
        if let firstDate = consumption.firstDate {
            earliestDay = min(earliestDay, calendar.startOfDay(for: firstDate))
        }
        for row in rows {
            let date = Date(timeIntervalSince1970: TimeInterval(row.observedAtMilliseconds) / 1_000)
            let day = calendar.startOfDay(for: date)
            if day < earliestDay { earliestDay = day }
            var aggregate = totals[day, default: UsageAggregate()]
            try aggregate.add(row, context: "daily")
            totals[day] = aggregate
            rowsByDay[day, default: []].append(row)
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
            let aggregate = totals[day, default: UsageAggregate()]
            let models = try modelRanking(from: rowsByDay[day, default: []])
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
        from rows: [StoredUsageQueryRow],
        consumption: QuotaConsumptionHistory,
        firstSubscribedAt: Date?,
        through now: Date,
        calendar: Calendar
    ) throws -> [DailyUsage] {
        guard let firstSubscribedAt, firstSubscribedAt <= now else { return [] }

        var totals: [Date: UsageAggregate] = [:]
        var modelTotals: [Date: [String: UsageAggregate]] = [:]
        for row in rows {
            let observedAt = Date(
                timeIntervalSince1970: TimeInterval(row.observedAtMilliseconds) / 1_000
            )
            guard let cycle = SubscriptionCycleCalculator.cycle(
                containing: observedAt,
                firstSubscribedAt: firstSubscribedAt,
                calendar: calendar
            ) else {
                continue
            }
            var aggregate = totals[cycle.start, default: UsageAggregate()]
            try aggregate.add(row, context: "subscriptionCycle")
            totals[cycle.start] = aggregate

            var cycleModelTotals = modelTotals[cycle.start, default: [:]]
            var modelAggregate = cycleModelTotals[row.model, default: UsageAggregate()]
            try modelAggregate.add(row, context: "subscriptionCycle.\(row.model)")
            cycleModelTotals[row.model] = modelAggregate
            modelTotals[cycle.start] = cycleModelTotals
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
            let aggregate = totals[start, default: UsageAggregate()]
            let models = modelRanking(from: modelTotals[start, default: [:]], overall: aggregate.total)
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

    private func replyCostEstimate(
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

    private func quotas(
        now: Date,
        calendar: Calendar
    ) throws -> (quotas: [QuotaSnapshot], issues: [DashboardIssue]) {
        let latest = try store.latestQuotas()
        let byKind = Dictionary(uniqueKeysWithValues: latest.map { ($0.observation.kind, $0.observation) })
        let nowMilliseconds = milliseconds(for: now)
        var snapshots: [QuotaSnapshot] = []
        var issues: [DashboardIssue] = []

        for kind in [QuotaKind.weekly] {
            guard let observation = byKind[kind] else { continue }
            let id = "7d"
            let expectedWindowMinutes = 10_080
            guard observation.windowMinutes == expectedWindowMinutes,
                  observation.remaining.isFinite, (0...1).contains(observation.remaining),
                  let resetsAt = observation.resetsAtMilliseconds else {
                issues.append(.invalidQuota(id: id))
                continue
            }
            guard resetsAt > nowMilliseconds else {
                issues.append(.expiredQuota(id: id))
                continue
            }
            snapshots.append(QuotaSnapshot(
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
            ))
        }
        return (snapshots, issues)
    }

    private func resolvedPlanName(from rows: [StoredUsageQueryRow]) -> String {
        let plan = rows
            .filter { !$0.plan.isInferred }
            .max {
                if $0.observedAtMilliseconds != $1.observedAtMilliseconds {
                    return $0.observedAtMilliseconds < $1.observedAtMilliseconds
                }
                return $0.fingerprint < $1.fingerprint
            }?.plan.kind ?? .free
        return plan.displayName
    }

    private func milliseconds(for date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded(.towardZero))
    }

    private func exclusiveEndMilliseconds(for date: Date) -> Int64 {
        let value = milliseconds(for: date)
        return value == Int64.max ? value : value + 1
    }
}

private struct ProjectUsageIdentityNode: Hashable {
    let name: String
    let identity: String
}

private struct WorkspaceUsageKey: Hashable {
    let id: String
    let name: String
    let rootCount: Int
    let isInferred: Bool

    init(identity: WorkspaceIdentity) {
        id = identity.id
        name = identity.name
        rootCount = identity.rootCount
        isInferred = identity.isInferred
    }
}

private struct WorkspaceRollupKey: Hashable {
    let partition: Int
    let provider: UsageProvider
    let threadID: String
    let turnID: String?
    let model: String
    let projectID: String
    let projectName: String
    let repositoryID: String?
    let workspace: WorkspaceUsageKey

    init(row: StoredUsageQueryRow, partition: Int) {
        self.partition = partition
        provider = row.provider
        threadID = row.threadID
        turnID = row.turnID
        model = row.model
        projectID = row.project.id
        projectName = row.project.name
        repositoryID = row.project.repositoryID
        workspace = WorkspaceUsageKey(identity: row.workspace)
    }
}

private struct WorkspaceUsageRollup {
    private let template: StoredUsageQueryRow
    private var latestMilliseconds: Int64
    private var aggregate = UsageAggregate()

    init(row: StoredUsageQueryRow) throws {
        template = row
        latestMilliseconds = row.observedAtMilliseconds
        try aggregate.add(row, context: "workspace.rollup")
    }

    mutating func add(_ row: StoredUsageQueryRow) throws {
        latestMilliseconds = max(latestMilliseconds, row.observedAtMilliseconds)
        try aggregate.add(row, context: "workspace.rollup")
    }

    var row: StoredUsageQueryRow {
        StoredUsageQueryRow(
            fingerprint: template.fingerprint,
            provider: template.provider,
            observedAtMilliseconds: latestMilliseconds,
            threadID: template.threadID,
            turnID: template.turnID,
            model: template.model,
            plan: template.plan,
            uncachedInputTokens: aggregate.uncachedInput,
            cachedInputTokens: aggregate.cachedInput,
            visibleOutputTokens: aggregate.visibleOutput,
            reasoningTokens: aggregate.reasoning,
            totalTokens: aggregate.total,
            project: template.project,
            workspace: template.workspace,
            sourceKind: template.sourceKind
        )
    }
}

private struct WorkspaceUsageMergeAnchor: Hashable {
    let workspaceName: String
    let identity: String
}

private struct WorkspaceUsageIdentityGraph {
    private var parents: [WorkspaceUsageKey: WorkspaceUsageKey] = [:]
    private var workspaceByAnchor: [WorkspaceUsageMergeAnchor: WorkspaceUsageKey] = [:]
    private var workspacesByID: [String: Set<WorkspaceUsageKey>] = [:]
    private var repositoryBackedWorkspaces: Set<WorkspaceUsageKey> = []
    private var explicitTargets: Set<WorkspaceUsageKey> = []

    mutating func add(identity: WorkspaceIdentity) {
        let workspace = WorkspaceUsageKey(identity: identity)
        add(workspace)
        for existing in workspacesByID[workspace.id] ?? [] {
            union(existing, workspace)
        }
        workspacesByID[workspace.id, default: []].insert(workspace)
    }

    mutating func add(_ row: StoredUsageQueryRow, workspace identity: WorkspaceIdentity, mergeByDirectory: Bool) {
        let workspace = WorkspaceUsageKey(identity: identity)
        add(identity: identity)

        if let repositoryID = row.project.repositoryID, !repositoryID.isEmpty {
            repositoryBackedWorkspaces.insert(workspace)
        }
        guard mergeByDirectory,
              workspace.id != WorkspaceIdentity.unknown.id,
              workspace.name != WorkspaceIdentity.unknown.name,
              workspace.rootCount == 1,
              !workspace.isInferred else { return }

        if row.project.id != ProjectIdentity.unknown.id {
            union(
                workspace,
                through: WorkspaceUsageMergeAnchor(
                    workspaceName: workspace.name,
                    identity: "path:\(row.project.id)"
                )
            )
        }
        if let repositoryID = row.project.repositoryID, !repositoryID.isEmpty {
            union(
                workspace,
                through: WorkspaceUsageMergeAnchor(
                    workspaceName: workspace.name,
                    identity: "repository:\(repositoryID)"
                )
            )
        }
    }

    mutating func merge(sourceWorkspaceID: String, into targetWorkspaceID: String) {
        guard let sources = workspacesByID[sourceWorkspaceID],
              let targets = workspacesByID[targetWorkspaceID],
              !sources.isEmpty,
              !targets.isEmpty else { return }
        for source in sources {
            for target in targets {
                union(source, target)
            }
        }
        explicitTargets.formUnion(targets)
    }

    mutating func canonicalAliases() -> [WorkspaceUsageKey: WorkspaceUsageKey] {
        var membersByRoot: [WorkspaceUsageKey: [WorkspaceUsageKey]] = [:]
        for workspace in Array(parents.keys) {
            membersByRoot[root(of: workspace), default: []].append(workspace)
        }

        var aliases: [WorkspaceUsageKey: WorkspaceUsageKey] = [:]
        for members in membersByRoot.values {
            guard let representative = members.sorted(by: isPreferredRepresentative).first else {
                continue
            }
            for workspace in members {
                aliases[workspace] = representative
            }
        }
        return aliases
    }

    private mutating func add(_ workspace: WorkspaceUsageKey) {
        if parents[workspace] == nil { parents[workspace] = workspace }
    }

    private mutating func union(
        _ workspace: WorkspaceUsageKey,
        through anchor: WorkspaceUsageMergeAnchor
    ) {
        guard let existing = workspaceByAnchor[anchor] else {
            workspaceByAnchor[anchor] = workspace
            return
        }
        union(existing, workspace)
    }

    private mutating func union(_ left: WorkspaceUsageKey, _ right: WorkspaceUsageKey) {
        let leftRoot = root(of: left)
        let rightRoot = root(of: right)
        if leftRoot != rightRoot {
            parents[rightRoot] = leftRoot
        }
    }

    private mutating func root(of workspace: WorkspaceUsageKey) -> WorkspaceUsageKey {
        add(workspace)
        guard let parent = parents[workspace], parent != workspace else { return workspace }
        let resolved = root(of: parent)
        parents[workspace] = resolved
        return resolved
    }

    private func isPreferredRepresentative(
        _ left: WorkspaceUsageKey,
        _ right: WorkspaceUsageKey
    ) -> Bool {
        let leftIsExplicitTarget = explicitTargets.contains(left)
        let rightIsExplicitTarget = explicitTargets.contains(right)
        if leftIsExplicitTarget != rightIsExplicitTarget {
            return leftIsExplicitTarget
        }
        let leftHasRepository = repositoryBackedWorkspaces.contains(left)
        let rightHasRepository = repositoryBackedWorkspaces.contains(right)
        if leftHasRepository != rightHasRepository {
            return leftHasRepository
        }
        if left.id != right.id { return left.id < right.id }
        if left.name != right.name { return left.name < right.name }
        if left.rootCount != right.rootCount { return left.rootCount < right.rootCount }
        return !left.isInferred && right.isInferred
    }
}

private struct ProjectUsageIdentityGraph {
    private var parents: [ProjectUsageIdentityNode: ProjectUsageIdentityNode] = [:]

    mutating func add(_ node: ProjectUsageIdentityNode) {
        if parents[node] == nil { parents[node] = node }
    }

    mutating func union(_ left: ProjectUsageIdentityNode, _ right: ProjectUsageIdentityNode) {
        add(left)
        add(right)
        let leftRoot = root(of: left)
        let rightRoot = root(of: right)
        if leftRoot != rightRoot {
            parents[rightRoot] = leftRoot
        }
    }

    mutating func root(of node: ProjectUsageIdentityNode) -> ProjectUsageIdentityNode {
        add(node)
        guard let parent = parents[node], parent != node else { return node }
        let resolved = root(of: parent)
        parents[node] = resolved
        return resolved
    }
}

private struct ProjectUsageAccumulator {
    let representativePathID: String
    let tokens: Int64
}

private struct ProjectConversationUsageAccumulator {
    var tokens: Int64
    var lastMessageAtMilliseconds: Int64
    var unattributedTokens: Int64
    var replies: [String: ProjectReplyUsageAccumulator]
}

private struct ProjectReplyUsageAccumulator {
    var subagentThreadIDs: Set<String> = []
    var modelCalls: Set<ProjectReplyModelCallKey>
    var modelUsage: [String: UsageAggregate]
    var uncachedInputTokens: Int64
    var cachedInputTokens: Int64
    var visibleOutputTokens: Int64
    var reasoningTokens: Int64
    var totalTokens: Int64
    var lastUsageAtMilliseconds: Int64
}

private struct ReplyWorkspaceOwnershipCandidate {
    var tokens: Int64
    var containsRootUsage: Bool
}

private struct ProjectReplyModelCallKey: Hashable {
    let threadID: String
    let turnID: String
    let model: String
}

private struct ThreadTurnKey: Hashable {
    let threadID: String
    let turnID: String
}

private struct ThreadReplyAttributionResolver {
    private static let spawnMatchToleranceMilliseconds: Int64 = 5_000

    private let rootThreadIDsByChildThreadID: [String: String]
    private let rootReplyByChildThreadID: [String: ThreadTurnKey]

    init(
        parentThreadIDsByChildThreadID: [String: String],
        childCreatedAtMillisecondsByThreadID: [String: Int64],
        lifecycleRows: [StoredTurnLifecycleQueryRow],
        spawnActivities: [StoredSpawnActivity]
    ) {
        let spawnCallsByThreadID = Dictionary(grouping: spawnActivities, by: \.threadID)
        let startsByThreadID = Dictionary(grouping: lifecycleRows.filter {
            $0.kind == .started && !$0.turnID.isEmpty
        }, by: \.threadID)

        var replies: [String: ThreadTurnKey] = [:]
        for (childThreadID, parentThreadID) in parentThreadIDsByChildThreadID {
            guard !parentThreadID.isEmpty,
                  let childCreatedAt = childCreatedAtMillisecondsByThreadID[childThreadID] else {
                continue
            }
            let nearestSpawn = spawnCallsByThreadID[parentThreadID]?.min { left, right in
                let leftDistance = Self.distance(
                    between: left.observedAtMilliseconds,
                    and: childCreatedAt
                )
                let rightDistance = Self.distance(
                    between: right.observedAtMilliseconds,
                    and: childCreatedAt
                )
                if leftDistance != rightDistance { return leftDistance < rightDistance }
                return left.observedAtMilliseconds < right.observedAtMilliseconds
            }
            if let nearestSpawn,
               Self.distance(
                between: nearestSpawn.observedAtMilliseconds,
                and: childCreatedAt
               ) <= Self.spawnMatchToleranceMilliseconds {
                replies[childThreadID] = ThreadTurnKey(
                    threadID: parentThreadID,
                    turnID: nearestSpawn.turnID
                )
                continue
            }

            let latestStartedTurn = startsByThreadID[parentThreadID]?
                .filter { $0.observedAtMilliseconds <= childCreatedAt }
                .max { left, right in
                    left.observedAtMilliseconds < right.observedAtMilliseconds
                }
            if let latestStartedTurn {
                replies[childThreadID] = ThreadTurnKey(
                    threadID: parentThreadID,
                    turnID: latestStartedTurn.turnID
                )
            }
        }
        var rootThreads: [String: String] = [:]
        for child in parentThreadIDsByChildThreadID.keys {
            var current = child
            var visited: Set<String> = [child]
            var hasCycle = false
            while let parent = parentThreadIDsByChildThreadID[current], !parent.isEmpty {
                guard visited.insert(parent).inserted else {
                    hasCycle = true
                    break
                }
                current = parent
            }
            if !hasCycle { rootThreads[child] = current }
        }
        rootThreadIDsByChildThreadID = rootThreads

        var rootReplies: [String: ThreadTurnKey] = [:]
        for child in replies.keys {
            var currentThread = child
            var lastReply: ThreadTurnKey?
            var visited: Set<String> = [child]
            var hasCycle = false
            while let parentReply = replies[currentThread] {
                guard visited.insert(parentReply.threadID).inserted else {
                    hasCycle = true
                    break
                }
                lastReply = parentReply
                currentThread = parentReply.threadID
            }
            if !hasCycle { rootReplies[child] = lastReply }
        }
        rootReplyByChildThreadID = rootReplies
    }

    func rootThreadID(for threadID: String) -> String {
        rootThreadIDsByChildThreadID[threadID] ?? threadID
    }

    func rootReplyKey(for key: ThreadTurnKey) -> ThreadTurnKey {
        rootReplyByChildThreadID[key.threadID] ?? key
    }

    private static func distance(between left: Int64, and right: Int64) -> Int64 {
        if left >= right {
            let (distance, overflow) = left.subtractingReportingOverflow(right)
            return overflow ? .max : distance
        }
        let (distance, overflow) = right.subtractingReportingOverflow(left)
        return overflow ? .max : distance
    }
}

private struct TurnLifecycleFact {
    var status: ProjectReplyUsageStatus = .unknown
    var startedAtMilliseconds: Int64?
    var endedAtMilliseconds: Int64?
    var closedIntervals: [TurnLifecycleInterval] = []
    var openedAtMilliseconds: Int64?

    mutating func closeOpenInterval(at endedAtMilliseconds: Int64) {
        guard let openedAtMilliseconds,
              endedAtMilliseconds > openedAtMilliseconds else {
            self.openedAtMilliseconds = nil
            return
        }
        closedIntervals.append(TurnLifecycleInterval(
            startedAtMilliseconds: openedAtMilliseconds,
            endedAtMilliseconds: endedAtMilliseconds
        ))
        self.openedAtMilliseconds = nil
    }
}

private struct TurnLifecycleInterval {
    let startedAtMilliseconds: Int64
    let endedAtMilliseconds: Int64
}

private struct TurnActivityFact {
    let skills: [ProjectReplyActivityCall]
    let tools: [ProjectReplyActivityCall]
}

private enum DashboardActivityWindow {
    case today, sevenDays, thirtyDays, allTime

    func count(for row: StoredDashboardActivityCount) -> Int {
        switch self {
        case .today: row.today
        case .sevenDays: row.sevenDays
        case .thirtyDays: row.thirtyDays
        case .allTime: row.allTime
        }
    }
}

private struct TurnActivityCounts {
    var skills: [String: Int] = [:]
    var tools: [String: Int] = [:]
}

enum DashboardQueryError: Error, Equatable {
    case invalidCalendarBoundary
    case tokenOverflow(context: String)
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

private struct UsageAggregate {
    var uncachedInput: Int64 = 0
    var cachedInput: Int64 = 0
    var visibleOutput: Int64 = 0
    var reasoning: Int64 = 0
    var total: Int64 = 0

    init() {}

    init(rows: [StoredUsageQueryRow]) throws {
        for row in rows {
            try add(row, context: "usage")
        }
    }

    mutating func add(_ row: StoredUsageQueryRow, context: String) throws {
        uncachedInput = try checkedAdd(uncachedInput, row.uncachedInputTokens, context: "\(context).uncached")
        cachedInput = try checkedAdd(cachedInput, row.cachedInputTokens, context: "\(context).cached")
        visibleOutput = try checkedAdd(visibleOutput, row.visibleOutputTokens, context: "\(context).visible")
        reasoning = try checkedAdd(reasoning, row.reasoningTokens, context: "\(context).reasoning")
        total = try checkedAdd(total, row.totalTokens, context: "\(context).total")
    }
}

private func checkedAdd(_ left: Int64, _ right: Int64, context: String) throws -> Int64 {
    let (sum, overflow) = left.addingReportingOverflow(right)
    guard !overflow else { throw DashboardQueryError.tokenOverflow(context: context) }
    return sum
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
        let groups = Dictionary(grouping: events.filter {
            $0.observation.kind == .weekly && $0.observation.windowMinutes == 10_080
        }, by: { $0.observation.observedAtMilliseconds })
        let sortedTokens = tokens.sorted { $0.timestamp < $1.timestamp }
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

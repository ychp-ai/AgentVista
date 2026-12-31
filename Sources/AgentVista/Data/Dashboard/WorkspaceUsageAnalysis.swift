import Foundation

struct WorkspaceAnalysisResult {
    let rankings: WorkspaceUsageSnapshot
    let worktimeByPeriodID: [String: Int64]
    let outputTokenRate: OutputTokenRate?
}

struct WorkspaceUsageAnalysis {
    let window: DashboardQueryWindow
    let sessionLastMessageTimes: [String: Int64]
    let sourceKindsByThread: [String: UsageSourceKind]
    let replies: ReplyAnalysis
    let workspaceAliases: [WorkspaceUsageKey: WorkspaceUsageKey]
    let workspaceConfigurations: [String: StoredWorkspaceConfiguration]
    let assignedWorkspaces: [String: WorkspaceUsageKey]
    let activityCounts: [StoredDashboardActivityCount]

    private var calendar: Calendar { window.calendar }

    func analyze(
        _ historicalRows: UsageEventSlice, history: DashboardHistoryAnalysis? = nil
    ) throws -> WorkspaceAnalysisResult {
        let trendDayStarts = try (0..<7).map { offset in
            guard let day = calendar.date(byAdding: .day, value: offset, to: window.sevenDayStart) else {
                throw DashboardQueryError.invalidCalendarBoundary
            }
            return DashboardQueryWindow.milliseconds(for: day)
        }
        // Partition before rollup so that replies spanning a period boundary
        // (including a mid-day subscription start) keep their exact counts.
        var boundaries = trendDayStarts + [window.todayStartMilliseconds, window.thirtyDayStartMilliseconds]
        let cycleStart = window.subscriptionCycle.map { DashboardQueryWindow.milliseconds(for: $0.start) }
        if let cycleStart { boundaries.append(cycleStart) }
        let rollups = try rollupWorkspaceRows(historicalRows, boundaries: boundaries, history: history)
        // Rows inside each partition follow first occurrence, not last usage time.
        // Only the offsets recorded while crossing boundaries are valid cuts.
        func since(_ start: Int64) -> ArraySlice<StoredUsageQueryRow> {
            let index = rollups.offsets[start] ?? rollups.rows.endIndex
            return rollups.rows[index...]
        }
        let sevenDayStart = window.sevenDayStartMilliseconds
        let trendRows = since(sevenDayStart)
        let dailyTotals = try workspaceTrend(from: trendRows)
        func ranking(_ period: DashboardActivityWindow, from start: Int64?) throws -> WorkspaceUsageRanking {
            try workspaceRanking(
                from: start.map(since) ?? rollups.rows[...],
                trendRows: period == .today ? trendRows : [],
                trendDayStarts: trendDayStarts, dailyTotals: dailyTotals,
                worktimeFromMilliseconds: start, activityCounts: activityCounts, activityWindow: period
            )
        }
        let workspaceUsage = WorkspaceUsageSnapshot(
            today: try ranking(.today, from: window.todayStartMilliseconds),
            sevenDays: try ranking(.sevenDays, from: sevenDayStart),
            thirtyDays: try ranking(.thirtyDays, from: window.thirtyDayStartMilliseconds),
            allTime: try ranking(.allTime, from: nil)
        )
        var worktimeByPeriodID: [String: Int64] = [
            "today": workspaceUsage.today.totalAIWorktimeMilliseconds,
            "sevenDays": workspaceUsage.sevenDays.totalAIWorktimeMilliseconds,
            "thirtyDays": workspaceUsage.thirtyDays.totalAIWorktimeMilliseconds,
            "allTime": workspaceUsage.allTime.totalAIWorktimeMilliseconds
        ]
        if let cycleStart {
            let subscriptionRanking = try workspaceRanking(
                from: since(cycleStart),
                trendRows: [], trendDayStarts: [], worktimeFromMilliseconds: cycleStart,
                activityCounts: [], activityWindow: .allTime
            )
            worktimeByPeriodID["subscriptionCycle"] = subscriptionRanking.totalAIWorktimeMilliseconds
        }
        return WorkspaceAnalysisResult(
            rankings: workspaceUsage, worktimeByPeriodID: worktimeByPeriodID,
            outputTokenRate: try replies.latestReplyOutputRate(from: rollups.rows[...])
        )
    }

    private func rollupWorkspaceRows(
        _ rows: UsageEventSlice,
        boundaries: [Int64],
        history: DashboardHistoryAnalysis?
    ) throws -> (rows: [StoredUsageQueryRow], offsets: [Int64: Int]) {
        var offsets: [Int64: Int] = [:]
        let starts = Array(Set(boundaries)).sorted()
        let prefixEnd = starts.first.map { rows.lowerBound(at: $0) } ?? rows.startIndex
        let prefix = history?.workspacePrefix(count: prefixEnd)
        let startIndex = prefix == nil ? rows.startIndex : prefixEnd
        var nextBoundary = 0
        var positions: [WorkspaceRollupKey: Int] = [:]
        var rollups: [WorkspaceUsageRollup] = []
        // usageEvents() returns rows in timestamp order, so each boundary is crossed once.
        for (offset, row) in rows[startIndex...].enumerated() {
            let index = startIndex + offset
            while nextBoundary < starts.count && row.observedAtMilliseconds >= starts[nextBoundary] {
                offsets[starts[nextBoundary]] = (prefix?.count ?? 0) + rollups.count
                positions.removeAll()
                nextBoundary += 1
            }
            let key = WorkspaceRollupKey(row: row)
            if let position = positions[key] {
                try rollups[position].add(row)
            } else {
                positions[key] = rollups.count
                rollups.append(try WorkspaceUsageRollup(row: row, index: index))
            }
        }
        var result = prefix ?? []
        result.reserveCapacity(result.count + rollups.count)
        for rollup in rollups { result.append(rollup.row(in: rows)) }
        if let history, prefix == nil, prefixEnd > 0, let first = starts.first {
            let end = offsets[first] ?? result.endIndex
            history.saveWorkspacePrefix(count: prefixEnd, rows: result[..<end])
        }
        return (result, offsets)
    }

    private func workspace(for row: StoredUsageQueryRow) -> WorkspaceUsageKey {
        if let assigned = assignedWorkspaces[row.threadID] { return assigned }
        let key = WorkspaceUsageKey(identity: row.workspace)
        return workspaceAliases[key] ?? key
    }

    private func workspaceTrend(
        from trendRows: ArraySlice<StoredUsageQueryRow>
    ) throws -> [WorkspaceUsageKey: [Int64: Int64]] {
        var dailyTotals: [WorkspaceUsageKey: [Int64: Int64]] = [:]
        for row in trendRows {
            let workspaceKey = workspace(for: row)
            let observedDate = Date(
                timeIntervalSince1970: TimeInterval(row.observedAtMilliseconds) / 1_000
            )
            let dayStart = DashboardQueryWindow.milliseconds(for: calendar.startOfDay(for: observedDate))
            let current = dailyTotals[workspaceKey]?[dayStart] ?? 0
            dailyTotals[workspaceKey, default: [:]][dayStart] = try checkedAdd(
                current,
                row.totalTokens,
                context: "workspace.daily"
            )
        }
        return dailyTotals
    }

    private func workspaceRanking(
        from rows: ArraySlice<StoredUsageQueryRow>,
        trendRows: ArraySlice<StoredUsageQueryRow>,
        trendDayStarts: [Int64],
        dailyTotals: [WorkspaceUsageKey: [Int64: Int64]] = [:],
        worktimeFromMilliseconds: Int64?,
        activityCounts: [StoredDashboardActivityCount],
        activityWindow: DashboardActivityWindow,
        direct: Bool = false
    ) throws -> WorkspaceUsageRanking {
        // A separate projection preserves each agent's own replies and lifecycle.
        // These rows are for drill-down only and never added to project totals.
        var subagentsByWorkspaceAndRoot: [String: [String: [ProjectConversationUsage]]] = [:]
        let replyAttribution = direct ? ThreadReplyAttributionResolver.direct : replies.attribution
        let turnLifecycleFacts = direct ? replies.directLifecycle : replies.lifecycle
        let threadTitlesByThreadID = replies.titles
        let worktimeToMilliseconds = window.nowMilliseconds
        if !direct {
            let childRows = rows.filter {
                replyAttribution.rootThreadID(for: $0.threadID) != $0.threadID
                    && ProjectConversationUsage.isIncludedInTaskMetrics(
                        displayTitle: threadTitlesByThreadID[$0.threadID]
                    )
            }
            if !childRows.isEmpty {
                let childRanking = try workspaceRanking(
                    from: childRows[...], trendRows: [], trendDayStarts: [],
                    worktimeFromMilliseconds: worktimeFromMilliseconds,
                    activityCounts: activityCounts, activityWindow: activityWindow, direct: true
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
        let turnActivityFacts = ReplyAnalysis.makeTurnActivityFacts(
            from: activityCounts,
            window: activityWindow,
            replyAttribution: replyAttribution,
            threadTitlesByThreadID: threadTitlesByThreadID
        )
        var identityGraph = ProjectUsageIdentityGraph()
        identityGraph.addProjects(in: rows)
        identityGraph.addProjects(in: trendRows)
        var ownership = ReplyWorkspaceOwnership()
        var workspaceTotals: [WorkspaceUsageKey: Int64] = [:]
        var projectTotals: [WorkspaceUsageKey: [ProjectUsageIdentityNode: ProjectUsageAccumulator]] = [:]
        var projectThreads: [WorkspaceUsageKey: [ProjectUsageIdentityNode: Set<String>]] = [:]
        var projectTurns: [WorkspaceUsageKey: [ProjectUsageIdentityNode: Set<ThreadTurnKey>]] = [:]
        var projectLastActivity: [WorkspaceUsageKey: [ProjectUsageIdentityNode: Int64]] = [:]
        var conversationTotals: [WorkspaceUsageKey: [String: ProjectConversationUsageAccumulator]] = [:]
        var overall: Int64 = 0
        for row in rows {
            let workspaceKey = workspace(for: row)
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
            let activityAt = sessionLastMessageTimes[row.threadID] ?? row.observedAtMilliseconds
            let replyKey = row.turnID.flatMap { turnID -> ThreadTurnKey? in
                guard !turnID.isEmpty else { return nil }
                return ReplyAnalysis.resolvedReplyKey(
                    threadID: row.threadID, turnID: turnID, replyAttribution: replyAttribution,
                    threadTitlesByThreadID: threadTitlesByThreadID
                )
            }
            if isIncludedInTaskMetrics {
                projectThreads[workspaceKey, default: [:]][projectKey, default: []].insert(taskThreadID)
                if let replyKey {
                    try ownership.record(row, reply: replyKey, workspace: workspaceKey)
                    projectTurns[workspaceKey, default: [:]][projectKey, default: []].insert(replyKey)
                }
                projectLastActivity[workspaceKey, default: [:]][projectKey] = max(
                    projectLastActivity[workspaceKey]?[projectKey] ?? Int64.min,
                    activityAt
                )
            }
            // In-place mutation avoids copying the conversation's replies for each event.
            try conversationTotals[workspaceKey, default: [:]][
                taskThreadID, default: ProjectConversationUsageAccumulator(lastMessageAtMilliseconds: activityAt)
            ].add(row, reply: replyKey, activityAt: activityAt)
            overall = try checkedAdd(overall, row.totalTokens, context: "workspaces.total")
        }

        guard overall > 0 else { return .empty }

        let replyWorkspaceOwners = ownership.owners()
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
                    let costEstimate = ModelUsageAnalysis.replyCostEstimate(from: usage.modelUsage)
                    let worktime = replyWorkspaceOwners[turnKey] == entry.key
                        ? ReplyAnalysis.aiWorktimeMilliseconds(
                            from: lifecycle,
                            fromMilliseconds: worktimeFromMilliseconds,
                            toMilliseconds: worktimeToMilliseconds
                        )
                        : 0
                    return ProjectReplyUsage(
                        id: turnID,
                        status: lifecycle?.status ?? .unknown,
                        modelCalls: modelCalls(from: usage.modelCalls),
                        uncachedInputTokens: Int(clamping: usage.tokens.uncachedInput),
                        cachedInputTokens: Int(clamping: usage.tokens.cachedInput),
                        visibleOutputTokens: Int(clamping: usage.tokens.visibleOutput),
                        reasoningTokens: Int(clamping: usage.tokens.reasoning),
                        totalTokens: Int(clamping: usage.tokens.total),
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
}

private struct ProjectUsageIdentityNode: Hashable {
    let name: String
    let identity: String
}

private extension StoredUsageQueryRow {
    // These sources have exactly one deduplicated usage event per model request.
    // Codex and Antigravity can report several deltas for the same call.
    var modelRequestID: String? {
        provider == .glm || provider == .deepSeek ? fingerprint : nil
    }
}

private struct WorkspaceRollupKey: Hashable {
    let requestID: String?
    let provider: UsageProvider
    let threadID: String
    let turnID: String?
    let model: String
    let projectID: String
    let projectName: String
    let repositoryID: String?
    let workspace: WorkspaceUsageKey

    init(row: StoredUsageQueryRow) {
        requestID = row.modelRequestID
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
    private let templateIndex: Int
    private var latestMilliseconds: Int64
    private var aggregate = UsageAggregate()

    init(row: StoredUsageQueryRow, index: Int) throws {
        templateIndex = index
        latestMilliseconds = row.observedAtMilliseconds
        try aggregate.add(row, context: "workspace.rollup")
    }

    mutating func add(_ row: StoredUsageQueryRow) throws {
        latestMilliseconds = max(latestMilliseconds, row.observedAtMilliseconds)
        try aggregate.add(row, context: "workspace.rollup")
    }

    func row(in rows: UsageEventSlice) -> StoredUsageQueryRow {
        let template = rows[templateIndex]
        return StoredUsageQueryRow(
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

private struct ProjectUsageIdentityGraph {
    private var parents: [ProjectUsageIdentityNode: ProjectUsageIdentityNode] = [:]

    mutating func addProjects(in rows: ArraySlice<StoredUsageQueryRow>) {
        for row in rows {
            let pathNode = ProjectUsageIdentityNode(
                name: row.project.name,
                identity: "path:\(row.project.id)"
            )
            add(pathNode)
            if let repositoryID = row.project.repositoryID {
                union(
                    pathNode,
                    ProjectUsageIdentityNode(
                        name: row.project.name,
                        identity: "repository:\(repositoryID)"
                    )
                )
            }
        }
    }

    private mutating func add(_ node: ProjectUsageIdentityNode) {
        if parents[node] == nil { parents[node] = node }
    }

    private mutating func union(_ left: ProjectUsageIdentityNode, _ right: ProjectUsageIdentityNode) {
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
    var tokens: Int64 = 0
    var lastMessageAtMilliseconds: Int64
    var unattributedTokens: Int64 = 0
    var replies: [String: ProjectReplyUsageAccumulator] = [:]

    mutating func add(_ row: StoredUsageQueryRow, reply: ThreadTurnKey?, activityAt: Int64) throws {
        tokens = try checkedAdd(tokens, row.totalTokens, context: "workspace.conversation.total")
        lastMessageAtMilliseconds = max(lastMessageAtMilliseconds, activityAt)
        guard let reply, let turnID = row.turnID else {
            unattributedTokens = try checkedAdd(
                unattributedTokens, row.totalTokens, context: "workspace.conversation.unattributed"
            )
            return
        }
        try replies[reply.turnID, default: ProjectReplyUsageAccumulator(
            lastUsageAtMilliseconds: row.observedAtMilliseconds
        )].add(row, sourceTurnID: turnID, ownerThreadID: reply.threadID)
    }
}

private struct ProjectReplyUsageAccumulator {
    var subagentThreadIDs: Set<String> = []
    var modelCalls: Set<ProjectReplyModelCallKey> = []
    var modelUsage: [String: UsageAggregate] = [:]
    var tokens = UsageAggregate()
    var lastUsageAtMilliseconds: Int64

    mutating func add(_ row: StoredUsageQueryRow, sourceTurnID: String, ownerThreadID: String) throws {
        if row.threadID != ownerThreadID { subagentThreadIDs.insert(row.threadID) }
        if !row.model.isEmpty {
            modelCalls.insert(ProjectReplyModelCallKey(
                threadID: row.threadID,
                turnID: row.modelRequestID ?? sourceTurnID,
                model: row.model
            ))
            try modelUsage[row.model, default: UsageAggregate()].add(row, context: "workspace.reply.model.\(row.model)")
        }
        try tokens.add(row, context: "workspace.reply")
        lastUsageAtMilliseconds = max(lastUsageAtMilliseconds, row.observedAtMilliseconds)
    }
}

private struct ProjectReplyModelCallKey: Hashable {
    let threadID: String
    let turnID: String
    let model: String
}

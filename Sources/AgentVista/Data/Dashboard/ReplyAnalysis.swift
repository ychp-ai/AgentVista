import Foundation

/// Root projections count a delegated reply once. Direct projections preserve
/// each child thread's own timing and calls for the drill-down view.
struct ReplyAnalysis {
    let parents: [String: String]
    let titles: [String: String]
    let attribution: ThreadReplyAttributionResolver
    let lifecycle: [ThreadTurnKey: TurnLifecycleFact]
    let directLifecycle: [ThreadTurnKey: TurnLifecycleFact]

    init(sessions: [StoredSession], metadata: UsageThreadMetadata,
         lifecycleRows: [StoredTurnLifecycleQueryRow], spawnActivities: [StoredSpawnActivity],
         matchingThreadIDs: Set<String>?) {
        titles = metadata.displayTitlesByThreadID
        var resolvedParentThreadIDs = metadata.parentThreadIDsByChildThreadID
        var childCreatedAtMilliseconds = sessions.reduce(into: [String: Int64]()) {
            result, session in
            if let createdAtMilliseconds = session.createdAtMilliseconds {
                result[session.threadID] = createdAtMilliseconds
            }
        }
        for (childThreadID, relation) in metadata.childThreadRelationsByChildThreadID {
            resolvedParentThreadIDs[childThreadID] = relation.parentThreadID
            childCreatedAtMilliseconds[childThreadID] = relation.childCreatedAtMilliseconds
        }
        if let matchingThreadIDs {
            resolvedParentThreadIDs = resolvedParentThreadIDs.filter {
                matchingThreadIDs.contains($0.key) && matchingThreadIDs.contains($0.value)
            }
        }
        parents = resolvedParentThreadIDs
        attribution = ThreadReplyAttributionResolver(
            parentThreadIDsByChildThreadID: resolvedParentThreadIDs,
            childCreatedAtMillisecondsByThreadID: childCreatedAtMilliseconds,
            lifecycleRows: lifecycleRows,
            spawnActivities: spawnActivities
        )
        let activeTurns = Set(sessions.compactMap { session -> ThreadTurnKey? in
            guard session.activity == .running,
                  let turnID = session.activeTurnID, !turnID.isEmpty else { return nil }
            return ThreadTurnKey(threadID: session.threadID, turnID: turnID)
        })
        lifecycle = Self.makeTurnLifecycleFacts(
            from: lifecycleRows, replyAttribution: attribution,
            threadTitlesByThreadID: titles, activeTurnKeys: activeTurns
        )
        directLifecycle = Self.makeTurnLifecycleFacts(
            from: lifecycleRows, replyAttribution: .direct,
            threadTitlesByThreadID: titles, activeTurnKeys: activeTurns
        )
    }

    func latestReplyOutputRate(from rows: ArraySlice<StoredUsageQueryRow>) throws -> OutputTokenRate? {
        try Self.latestReplyOutputRate(
            from: rows, lifecycleFacts: lifecycle, replyAttribution: attribution, threadTitlesByThreadID: titles
        )
    }

    private static func makeTurnLifecycleFacts(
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

    static func makeTurnActivityFacts(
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

    static func resolvedReplyKey(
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

    private static func activityCalls(from counts: [String: Int]) -> [ProjectReplyActivityCall] {
        counts.map { name, count in
            ProjectReplyActivityCall(name: name, count: count)
        }
        .sorted { left, right in
            if left.count != right.count { return left.count > right.count }
            return left.name.localizedCaseInsensitiveCompare(right.name) == .orderedAscending
        }
    }

    private static func latestReplyOutputRate(
        from rows: ArraySlice<StoredUsageQueryRow>,
        lifecycleFacts: [ThreadTurnKey: TurnLifecycleFact],
        replyAttribution: ThreadReplyAttributionResolver,
        threadTitlesByThreadID: [String: String]
    ) throws -> OutputTokenRate? {
        guard !lifecycleFacts.isEmpty else { return nil }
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
        return candidates.min {
            if $0.1.measuredAt != $1.1.measuredAt { return $0.1.measuredAt > $1.1.measuredAt }
            if $0.0.threadID != $1.0.threadID { return $0.0.threadID < $1.0.threadID }
            return $0.0.turnID < $1.0.turnID
        }?.1
    }

    static func aiWorktimeMilliseconds(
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

    private static func clippedDuration(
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
}

struct ThreadTurnKey: Hashable {
    let threadID: String
    let turnID: String
}

struct ThreadReplyAttributionResolver {
    static let direct = ThreadReplyAttributionResolver(
        parentThreadIDsByChildThreadID: [:], childCreatedAtMillisecondsByThreadID: [:],
        lifecycleRows: [], spawnActivities: []
    )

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

struct TurnLifecycleFact {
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

struct TurnLifecycleInterval {
    let startedAtMilliseconds: Int64
    let endedAtMilliseconds: Int64
}

struct TurnActivityFact {
    let skills: [ProjectReplyActivityCall]
    let tools: [ProjectReplyActivityCall]
}

enum DashboardActivityWindow {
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

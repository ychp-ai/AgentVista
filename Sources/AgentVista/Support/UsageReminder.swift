import Foundation

enum UsageReminderQuota: String, CaseIterable, Codable, Hashable, Sendable {
    case fiveHour = "5h"
    case weekly = "7d"

    var title: String {
        switch self {
        case .fiveHour: "5H"
        case .weekly: "7d"
        }
    }
}

enum UsageReminderThreshold: Int, CaseIterable, Codable, Hashable, Sendable {
    case twenty = 20
    case ten = 10
    case five = 5

    static let defaultValues = Set(Self.allCases)
}

struct UsageReminderConfiguration: Equatable, Sendable {
    let isEnabled: Bool
    let quotas: Set<UsageReminderQuota>
    let thresholds: Set<UsageReminderThreshold>

    static let standard = UsageReminderConfiguration(
        isEnabled: false,
        quotas: [.weekly],
        thresholds: UsageReminderThreshold.defaultValues
    )

    static func load(from defaults: UserDefaults) -> UsageReminderConfiguration {
        var thresholds: Set<UsageReminderThreshold> = []
        if defaults.boolValue(forKey: AppPreferenceKeys.remindsAtTwentyPercent, default: true) {
            thresholds.insert(.twenty)
        }
        if defaults.boolValue(forKey: AppPreferenceKeys.remindsAtTenPercent, default: true) {
            thresholds.insert(.ten)
        }
        if defaults.boolValue(forKey: AppPreferenceKeys.remindsAtFivePercent, default: true) {
            thresholds.insert(.five)
        }

        var quotas: Set<UsageReminderQuota> = []
        if defaults.boolValue(forKey: AppPreferenceKeys.weeklyReminderEnabled, default: true) {
            quotas.insert(.weekly)
        }
        return UsageReminderConfiguration(
            isEnabled: defaults.boolValue(
                forKey: AppPreferenceKeys.usageRemindersEnabled,
                default: false
            ),
            quotas: quotas,
            thresholds: thresholds.isEmpty ? UsageReminderThreshold.defaultValues : thresholds
        )
    }
}

struct UsageReminderCheckpoint: Codable, Equatable, Sendable {
    static let currentVersion = 1

    struct QuotaState: Codable, Equatable, Sendable {
        var resetsAtMilliseconds: Int64
        var deliveredThresholds: Set<Int>
        var lastObservedAtMilliseconds: Int64
        var lastRemaining: Double
        // Optional for compatibility with existing v1 checkpoints.
        var lastDeliveredAtByThreshold: [String: Int64]? = nil
    }

    var version: Int
    var quotas: [String: QuotaState]

    static let empty = UsageReminderCheckpoint(
        version: currentVersion,
        quotas: [:]
    )
}

enum UsageReminderCheckpointCodec {
    static func decode(_ data: Data?) -> UsageReminderCheckpoint {
        guard let data,
              let checkpoint = try? JSONDecoder().decode(UsageReminderCheckpoint.self, from: data),
              checkpoint.version == UsageReminderCheckpoint.currentVersion else {
            return .empty
        }
        return checkpoint
    }

    static func encode(_ checkpoint: UsageReminderCheckpoint) -> Data? {
        try? JSONEncoder().encode(checkpoint)
    }
}

struct UsageReminderEvent: Equatable, Sendable {
    let quota: UsageReminderQuota
    let remainingPercent: Int
    let threshold: UsageReminderThreshold
    let resetsAtMilliseconds: Int64
    let resetDateText: String
}

struct UsageReminderEvaluation: Equatable, Sendable {
    let events: [UsageReminderEvent]
    let baselineCheckpoint: UsageReminderCheckpoint
    let deliveredCheckpoint: UsageReminderCheckpoint
}

enum UsageReminderEvaluator {
    static func evaluate(
        quotas: [QuotaSnapshot],
        configuration: UsageReminderConfiguration,
        checkpoint: UsageReminderCheckpoint,
        now: Date,
        calendar: Calendar = .current
    ) -> UsageReminderEvaluation {
        guard configuration.isEnabled else {
            return UsageReminderEvaluation(
                events: [],
                baselineCheckpoint: checkpoint,
                deliveredCheckpoint: checkpoint
            )
        }

        let snapshots = Dictionary(uniqueKeysWithValues: quotas.compactMap { snapshot in
            UsageReminderQuota(rawValue: snapshot.id).map { ($0, snapshot) }
        })
        var baseline = checkpoint.version == UsageReminderCheckpoint.currentVersion
            ? checkpoint
            : .empty
        var delivered = baseline
        var events: [UsageReminderEvent] = []

        for quota in UsageReminderQuota.allCases where configuration.quotas.contains(quota) {
            guard let snapshot = snapshots[quota],
                  snapshot.remaining.isFinite,
                  (0...1).contains(snapshot.remaining),
                  let observedAt = snapshot.observedAt else {
                continue
            }

            let observedMilliseconds = milliseconds(observedAt)
            let previous = baseline.quotas[quota.rawValue]
            if let previous,
               observedMilliseconds < previous.lastObservedAtMilliseconds {
                continue
            }

            // An empty sliding window is fully recovered and has no next expiry.
            // Record that recovery so a later rapid drop can rearm the thresholds.
            if quota == .fiveHour, snapshot.remaining == 1, snapshot.resetsAt == nil {
                if var recovered = previous {
                    recovered.deliveredThresholds.removeAll()
                    recovered.lastObservedAtMilliseconds = observedMilliseconds
                    recovered.lastRemaining = snapshot.remaining
                    baseline.quotas[quota.rawValue] = recovered
                    delivered.quotas[quota.rawValue] = recovered
                }
                continue
            }
            guard let resetsAt = snapshot.resetsAt, resetsAt > now else { continue }
            let resetMilliseconds = milliseconds(resetsAt)

            var baselineState: UsageReminderCheckpoint.QuotaState
            if let previous, quota == .fiveHour || previous.resetsAtMilliseconds == resetMilliseconds {
                baselineState = previous
                baselineState.resetsAtMilliseconds = resetMilliseconds
                baselineState.lastObservedAtMilliseconds = max(
                    previous.lastObservedAtMilliseconds,
                    observedMilliseconds
                )
                baselineState.lastRemaining = snapshot.remaining
            } else {
                baselineState = UsageReminderCheckpoint.QuotaState(
                    resetsAtMilliseconds: resetMilliseconds,
                    deliveredThresholds: [],
                    lastObservedAtMilliseconds: observedMilliseconds,
                    lastRemaining: snapshot.remaining
                )
            }
            if quota == .fiveHour {
                // Rearm only after recovering one percentage point above each threshold.
                // Reset timestamps move continuously for a sliding window and are not cycle IDs.
                baselineState.deliveredThresholds = Set(baselineState.deliveredThresholds.filter {
                    snapshot.remaining <= Double($0) / 100 + 0.01
                })
            }
            baseline.quotas[quota.rawValue] = baselineState
            delivered.quotas[quota.rawValue] = baselineState

            let reached = configuration.thresholds.filter { threshold in
                guard snapshot.remaining <= Double(threshold.rawValue) / 100,
                      !baselineState.deliveredThresholds.contains(threshold.rawValue) else { return false }
                guard quota == .fiveHour,
                      let previousDelivery = baselineState.lastDeliveredAtByThreshold?[String(threshold.rawValue)] else { return true }
                // One hour per threshold avoids notification bursts after rapid oscillations.
                return Double(observedMilliseconds) - Double(previousDelivery) >= 3_600_000
            }
            guard let mostUrgent = reached.min(by: { $0.rawValue < $1.rawValue }) else {
                continue
            }

            var deliveredState = baselineState
            deliveredState.deliveredThresholds.formUnion(
                UsageReminderThreshold.allCases
                    .filter { $0.rawValue >= mostUrgent.rawValue }
                    .map(\.rawValue)
            )
            if quota == .fiveHour {
                var times = deliveredState.lastDeliveredAtByThreshold ?? [:]
                for threshold in UsageReminderThreshold.allCases where threshold.rawValue >= mostUrgent.rawValue {
                    times[String(threshold.rawValue)] = observedMilliseconds
                }
                deliveredState.lastDeliveredAtByThreshold = times
            }
            delivered.quotas[quota.rawValue] = deliveredState
            events.append(UsageReminderEvent(
                quota: quota,
                remainingPercent: snapshot.remainingPercent,
                threshold: mostUrgent,
                resetsAtMilliseconds: resetMilliseconds,
                resetDateText: UsageReminderResetFormatter.string(
                    resetsAtMilliseconds: resetMilliseconds,
                    calendar: calendar
                )
            ))
        }

        return UsageReminderEvaluation(
            events: events,
            baselineCheckpoint: baseline,
            deliveredCheckpoint: delivered
        )
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }
}

enum UsageReminderResetFormatter {
    static func string(
        resetsAtMilliseconds: Int64,
        calendar: Calendar
    ) -> String {
        let resetDate = Date(
            timeIntervalSince1970: TimeInterval(resetsAtMilliseconds) / 1_000
        )
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: resetDate)
    }
}

struct UsageReminderNotification: Equatable, Sendable {
    static let categoryIdentifier = "usage-reminder"
    static let identifierPrefix = "usage-reminder-v1"

    let identifier: String
    let title: String
    let body: String

    init?(events: [UsageReminderEvent]) {
        guard !events.isEmpty else { return nil }
        let ordered = events.sorted { lhs, rhs in
            UsageReminderQuota.allCases.firstIndex(of: lhs.quota) ?? 0
                < UsageReminderQuota.allCases.firstIndex(of: rhs.quota) ?? 0
        }
        identifier = Self.identifierPrefix + "." + ordered.map {
            "\($0.quota.rawValue)-\($0.resetsAtMilliseconds)-\($0.threshold.rawValue)"
        }.joined(separator: ".")
        if ordered.allSatisfy({ $0.quota == .weekly }) {
            title = "Codex 额度提醒"
        } else if ordered.allSatisfy({ $0.quota == .fiveHour }) {
            title = "Antigravity 额度提醒"
        } else {
            title = "额度提醒"
        }
        body = ordered.map {
            if $0.quota == .fiveHour {
                return "Antigravity 5H 剩余 \($0.remainingPercent)%，\($0.resetDateText) 重置。"
            }
            return "7d 剩余 \($0.remainingPercent)%，\($0.resetDateText) 重置。"
        }.joined(separator: "\n")
    }
}

private extension UserDefaults {
    func boolValue(forKey key: String, default defaultValue: Bool) -> Bool {
        object(forKey: key) as? Bool ?? defaultValue
    }
}

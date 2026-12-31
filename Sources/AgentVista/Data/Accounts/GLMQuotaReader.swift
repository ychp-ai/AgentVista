import CoreFoundation
import Foundation

/// Parses the GLM Coding Plan quota response. A monthly TIME_LIMIT is the MCP tool
/// allowance, separate from the five-hour model allowance. Only legacy
/// unlabelled token windows use reset horizons to identify the period.
/// https://github.com/zai-org/zcode/blob/main/docs/coding-plan-quota-remaining-api.md
enum GLMQuotaReader {
    private static let fiveHourHorizon: TimeInterval = 5 * 3_600 + 3_600
    private static let monthlyHorizon: TimeInterval = 32 * 86_400

    static func fetch(region: GLMRegion, key: String, observedAt: Date, calendar: Calendar) async -> [QuotaSnapshot]? {
        guard let data = await AccountAPI.fetch(AccountCredential(region: region, key: key)) else { return nil }
        return parse(data, region: region, observedAt: observedAt, calendar: calendar)
    }

    static func parse(_ data: Data, region: GLMRegion, observedAt: Date, calendar: Calendar) -> [QuotaSnapshot]? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        if root["success"] as? Bool == false { return nil }
        if let code = root["code"] as? NSNumber, CFGetTypeID(code) != CFBooleanGetTypeID(), code.intValue != 200 {
            return nil
        }
        guard let payload = root["data"] as? [String: Any] ?? (root["limits"] == nil ? nil : root),
              let limits = payload["limits"] as? [[String: Any]] else { return nil }

        let plan = GLMPlanLevel(apiValue: payload["level"] as? String)
        let observed = milliseconds(observedAt)
        var candidates: [Limit] = []
        for limit in limits {
            guard let type = limit["type"] as? String,
                  let usedPercent = usedPercent(limit), usedPercent.isFinite, (0...100).contains(usedPercent) else { continue }
            let window: QuotaWindow?
            let unit = integer(limit["unit"])
            let number = integer(limit["number"])
            switch (type, unit, number) {
            case ("TOKENS_LIMIT", 3, 5): window = .fiveHour
            case ("TIME_LIMIT", 5, 1): window = .monthly
            case ("TOKENS_LIMIT", nil, nil) where limit["unit"] == nil && limit["number"] == nil:
                window = explicitWindow(limit)
                if limit["window"] != nil && window == nil { continue }
            default: continue
            }

            let rawReset = limit["nextResetTime"] ?? limit["next_reset_time"]
            let reset: Int64?
            if rawReset == nil || rawReset is NSNull {
                // Before the first use, the provider can report 0% used without starting a timer.
                guard type == "TOKENS_LIMIT", window == .fiveHour, usedPercent == 0,
                      limit["percentage"] != nil else { continue }
                reset = nil
            } else {
                guard let validReset = milliseconds(rawReset), validReset > observed else { continue }
                reset = validReset
            }
            candidates.append(Limit(usedPercent: usedPercent, resetsAtMilliseconds: reset, window: window,
                                    isMCP: type == "TIME_LIMIT"))
        }

        let ordered = candidates.sorted { ($0.resetsAtMilliseconds ?? .max) < ($1.resetsAtMilliseconds ?? .max) }
        let implicit = ordered.filter { $0.window == nil }
        var windows: [QuotaWindow: Limit] = [:]
        for (index, limit) in ordered.enumerated() {
            let window: QuotaWindow
            if let explicit = limit.window {
                window = explicit
            } else if implicit.count == 2, implicit.count == ordered.count {
                // Two unlabelled pools are the 5-hour and the monthly limit. Horizon alone
                // is ambiguous at a month boundary, so order decides.
                window = index == 0 ? .fiveHour : .monthly
            } else {
                guard let reset = limit.resetsAtMilliseconds else { continue }
                let horizon = TimeInterval(reset - observed) / 1_000
                if horizon <= fiveHourHorizon {
                    window = .fiveHour
                } else if horizon <= monthlyHorizon {
                    window = .monthly
                } else {
                    continue
                }
            }
            if windows[window] == nil { windows[window] = limit }
        }

        return [QuotaWindow.fiveHour, .monthly, .weekly].compactMap { window -> QuotaSnapshot? in
            guard let limit = windows[window] else { return nil }
            let title = switch window {
            case .fiveHour: "5 小时"
            case .weekly: "7 天"
            case .monthly: limit.isMCP ? "MCP 月" : "月"
            }
            return QuotaSnapshot(
                id: "glm-\(region.rawValue)-\(window.rawValue)",
                title: title,
                remaining: (100 - limit.usedPercent) / 100,
                resetText: limit.resetsAtMilliseconds.map {
                    QuotaResetFormatter.string(resetsAtMilliseconds: $0, now: observedAt, calendar: calendar)
                } ?? "未提供重置时间",
                resetsAt: limit.resetsAtMilliseconds.map { Date(timeIntervalSince1970: TimeInterval($0) / 1_000) },
                observedAt: observedAt,
                provider: .glm,
                window: window,
                group: "GLM Coding Plan",
                observationSource: "GLM API 最近观测",
                glmPlan: plan
            )
        }
    }

    private struct Limit {
        let usedPercent: Double
        let resetsAtMilliseconds: Int64?
        let window: QuotaWindow?
        let isMCP: Bool
    }

    private static func integer(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        return Int(exactly: number.doubleValue)
    }

    /// `percentage` is the share used. Without it, derive the share from usage and remaining.
    private static func usedPercent(_ limit: [String: Any]) -> Double? {
        if let number = limit["percentage"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
            return number.doubleValue
        }
        if let text = limit["percentage"] as? String { return Double(text) }
        guard let usage = limit["usage"] as? NSNumber, CFGetTypeID(usage) != CFBooleanGetTypeID(),
              let remaining = limit["remaining"] as? NSNumber, CFGetTypeID(remaining) != CFBooleanGetTypeID(),
              usage.doubleValue + remaining.doubleValue > 0 else { return nil }
        return usage.doubleValue / (usage.doubleValue + remaining.doubleValue) * 100
    }

    private static func explicitWindow(_ limit: [String: Any]) -> QuotaWindow? {
        guard let raw = limit["window"] as? String else { return nil }
        return switch raw.lowercased() {
        case "5h", "5hour", "five_hour", "fivehour": .fiveHour
        case "weekly", "7d": .weekly
        case "monthly", "month", "1mo": .monthly
        default: nil
        }
    }

    /// Accepts epoch milliseconds or seconds, as a number or a numeric string.
    private static func milliseconds(_ value: Any?) -> Int64? {
        let number: NSNumber?
        if let value = value as? NSNumber { number = value } else if let text = value as? String { number = NSNumber(value: Double(text) ?? .nan) } else { number = nil }
        guard let number, CFGetTypeID(number) != CFBooleanGetTypeID(), number.doubleValue.isFinite else { return nil }
        let raw = number.doubleValue
        let scaled = raw < 1e11 ? raw * 1_000 : raw
        guard scaled > 0, scaled < Double(Int64.max) / 1_000 else { return nil }
        return Int64(scaled.rounded())
    }

    private static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000).rounded())
    }
}

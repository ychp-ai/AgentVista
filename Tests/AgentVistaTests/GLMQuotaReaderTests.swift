import Foundation
import XCTest
@testable import AgentVista

final class GLMQuotaReaderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let calendar = Calendar(identifier: .gregorian)

    private func milliseconds(_ secondsFromNow: TimeInterval) -> Int64 {
        Int64(((1_700_000_000 + secondsFromNow) * 1_000).rounded())
    }

    private func parse(_ json: String, region: GLMRegion = .china) -> [QuotaSnapshot]? {
        GLMQuotaReader.parse(Data(json.utf8), region: region, observedAt: now, calendar: calendar)
    }

    func testPlanLevelTravelsWithEveryWindowAndExpiresWithTheAccountObservation() throws {
        for (raw, level) in [("lite", GLMPlanLevel.lite), (" Pro ", .pro), ("MAX", .max)] {
            let quotas = try XCTUnwrap(parse("""
            {"code":200,"data":{"level":"\(raw)","limits":[
              {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":0},
              {"type":"TIME_LIMIT","unit":5,"number":1,"percentage":4,"nextResetTime":\(milliseconds(3600))}
            ]}}
            """))
            XCTAssertEqual(quotas.map(\.glmPlan), [level, level])
            let snapshot = DashboardSnapshot(planName: "Plus", updatedText: "", periods: [], quotas: quotas, models: [], dailyUsage: [])
            let display = DashboardQuotaPresentation(snapshot: snapshot, quotaScope: .all, antigravityPlan: .unspecified)
            XCTAssertEqual(display.title(for: .glm, at: now.addingTimeInterval(301)), "GLM Coding Plan · \(level.rawValue)")
            XCTAssertEqual(display.title(for: .glm, at: now.addingTimeInterval(3601)), "GLM Coding Plan")
            XCTAssertEqual(display.title(for: .codex, at: now), "Codex · Plus")
            XCTAssertEqual(StatusItemQuotaLabel.text(for: quotas[0]), "GLM 5H")
            XCTAssertEqual(StatusItemQuotaLabel.tooltipName(for: quotas[0]), "GLM \(level.rawValue) 5 小时额度")
        }
    }

    func testFlatResponseAndUnknownPlanDoNotInferTierFromLimit() throws {
        let limits = #""limits":[{"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":0}]"#
        let flat = try XCTUnwrap(parse(#"{"level":"pro",\#(limits)}"#, region: .global))
        XCTAssertEqual(flat.glmPlan(at: now), .pro)
        for value in [#""not-a-plan""#, "42", "null", "true"] {
            let quotas = try XCTUnwrap(parse(#"{"data":{"level":\#(value),\#(limits)}}"#))
            XCTAssertNil(quotas.glmPlan(at: now))
            XCTAssertEqual(quotas.map(\.remainingPercent), [100])
        }
    }

    func testIdleFiveHourAndMonthlyMCPAreBothVisibleWithoutInventingAReset() throws {
        let quotas = try XCTUnwrap(parse("""
        {"code":200,"success":true,"data":{"limits":[
          {"type":"TIME_LIMIT","unit":5,"number":1,"usage":100,"currentValue":25,
           "remaining":75,"percentage":25,"nextResetTime":\(milliseconds(3600))},
          {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":0}
        ]}}
        """))
        XCTAssertEqual(quotas.map(\.window), [.fiveHour, .monthly])
        XCTAssertEqual(quotas.map(\.remainingPercent), [100, 75])
        XCTAssertEqual(quotas.map(\.compactTitle), ["GLM 5H", "GLM MCP 月"])
        let idle = try XCTUnwrap(quotas.first)
        XCTAssertNil(idle.resetsAt)
        XCTAssertNil(idle.resetCountdown(now: now))
        XCTAssertEqual(MenuBarQuotaResetText.text(for: idle, now: now), "未提供重置时间")
        let snapshot = DashboardSnapshot(planName: "", updatedText: "", periods: [], quotas: quotas, models: [], dailyUsage: [])
        XCTAssertEqual(snapshot.displayed(at: now.addingTimeInterval(299)).quotas.count, 2)
        XCTAssertEqual(snapshot.displayed(at: now.addingTimeInterval(300)).quotas.map(\.window), [.monthly])
        XCTAssertEqual(snapshot.displayed(at: now.addingTimeInterval(3600)).quotas.count, 0)
        let status = StatusItemPresentation(snapshot: snapshot, configuration: .standard, now: now)
        XCTAssertEqual(status.metrics.map(\.label), ["GLM 5H", "GLM MCP 月"])
        XCTAssertTrue(status.tooltip.contains("GLM MCP 月额度"))
    }

    func testRejectsUnknownUnitsExpiredAndMalformedWindowsEvenAtZeroUsage() {
        let quotas = parse("""
        {"data":{"limits":[
          {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":0,"nextResetTime":\(milliseconds(-60))},
          {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":0,"nextResetTime":"invalid"},
          {"type":"TOKENS_LIMIT","unit":3,"number":5,"percentage":15},
          {"type":"TOKENS_LIMIT","unit":3,"number":99,"percentage":0,"nextResetTime":\(milliseconds(1000))},
          {"type":"TIME_LIMIT","unit":5,"number":true,"percentage":0,"nextResetTime":\(milliseconds(1000))},
          {"type":"TIME_LIMIT","unit":5,"number":2,"percentage":0,"nextResetTime":\(milliseconds(1000))},
          {"type":"TIME_LIMIT","unit":5,"number":1,"percentage":0},
          {"type":"TOKENS_LIMIT","percentage":0}
        ]}}
        """)
        XCTAssertEqual(quotas?.count, 0)
    }

    func testTwoUnlabelledTokenLimitsResolveByResetOrder() {
        let quotas = parse("""
        {"code":200,"data":{"limits":[
          {"type":"TOKENS_LIMIT","percentage":12.5,"usage":125,"remaining":875,"nextResetTime":\(milliseconds(2 * 3_600))},
          {"type":"TOKENS_LIMIT","percentage":40,"usage":400,"remaining":600,"nextResetTime":\(milliseconds(20 * 86_400))}
        ]}}
        """)
        XCTAssertEqual(quotas?.map(\.id), ["glm-china-5h", "glm-china-monthly"])
        XCTAssertEqual(quotas?.map(\.window), [.fiveHour, .monthly])
        XCTAssertEqual(quotas?.map(\.remainingPercent), [88, 60])
        XCTAssertEqual(quotas?.map(\.provider), [.glm, .glm])
        XCTAssertEqual(quotas?.map(\.group), ["GLM Coding Plan", "GLM Coding Plan"])
        XCTAssertEqual(quotas?.map(\.observationSource), ["GLM API 最近观测", "GLM API 最近观测"])
        XCTAssertEqual(quotas?.first?.title, "5 小时")
        XCTAssertEqual(quotas?.last?.title, "月")
        XCTAssertEqual(quotas?.first?.compactTitle, "GLM 5H")
        XCTAssertEqual(quotas?.last?.compactTitle, "GLM 月")
        XCTAssertEqual(quotas?.first?.observedAt, now)
        XCTAssertEqual(quotas?.map { $0.resetsAt?.timeIntervalSince1970 }, [1_700_000_000 + 2 * 3_600, 1_700_000_000 + 20 * 86_400])
    }

    func testMonthBoundaryOrderDecidesWhenBothResetsFallInTheSameHorizon() {
        // The monthly pool resets in under an hour; horizon alone would misread it as 5h.
        let quotas = parse("""
        {"data":{"limits":[
          {"type":"TOKENS_LIMIT","percentage":10,"nextResetTime":\(milliseconds(30 * 60))},
          {"type":"TOKENS_LIMIT","percentage":80,"nextResetTime":\(milliseconds(3 * 3_600))}
        ]}}
        """)
        XCTAssertEqual(quotas?.map(\.window), [.fiveHour, .monthly])
        XCTAssertEqual(quotas?.map(\.remainingPercent), [90, 20])
    }

    func testSingleLimitIsClassifiedByHorizon() {
        let short = parse("""
        {"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":5,"nextResetTime":\(milliseconds(4 * 3_600))}]}}
        """)
        XCTAssertEqual(short?.map(\.window), [.fiveHour])
        let long = parse("""
        {"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":5,"nextResetTime":\(milliseconds(15 * 86_400))}]}}
        """)
        XCTAssertEqual(long?.map(\.window), [.monthly])
        let beyond = parse("""
        {"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":5,"nextResetTime":\(milliseconds(200 * 86_400))}]}}
        """)
        XCTAssertEqual(beyond?.count, 0, "A reset further than a month away is not a known window")
    }

    func testExplicitWindowFieldWinsOverHorizon() {
        let quotas = parse("""
        {"data":{"limits":[
          {"type":"TOKENS_LIMIT","percentage":1,"window":"monthly","nextResetTime":\(milliseconds(3 * 3_600))},
          {"type":"TOKENS_LIMIT","percentage":2,"window":"5h","nextResetTime":\(milliseconds(20 * 86_400))}
        ]}}
        """)
        XCTAssertEqual(quotas?.map(\.window), [.fiveHour, .monthly])
        XCTAssertEqual(quotas?.map(\.remainingPercent), [98, 99])
    }

    func testRegionIsPartOfTheSnapshotIdentity() {
        let json = """
        {"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":1,"nextResetTime":\(milliseconds(3_600))}]}}
        """
        XCTAssertEqual(parse(json, region: .global)?.map(\.id), ["glm-global-5h"])
        XCTAssertEqual(parse(json, region: .china)?.map(\.id), ["glm-china-5h"])
    }

    func testDerivesUsedShareFromUsageAndRemainingWithoutPercentage() {
        let quotas = parse("""
        {"data":{"limits":[{"type":"TOKENS_LIMIT","usage":25,"remaining":75,"nextResetTime":\(milliseconds(3_600))}]}}
        """)
        XCTAssertEqual(quotas?.map(\.remainingPercent), [75])
    }

    func testAcceptsSecondsAndStringTimestamps() {
        let seconds = parse("""
        {"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":1,"nextResetTime":\(1_700_000_000 + 3_600)}]}}
        """)
        XCTAssertEqual(seconds?.map(\.window), [.fiveHour])
        let text = parse("""
        {"data":{"limits":[{"type":"TOKENS_LIMIT","percentage":"1","nextResetTime":"\(milliseconds(3_600))"}]}}
        """)
        XCTAssertEqual(text?.map(\.window), [.fiveHour])
        XCTAssertEqual(text?.map(\.remainingPercent), [99])
    }

    func testAcceptsTopLevelLimitsEnvelopeAndAbsentCode() {
        let quotas = parse("""
        {"limits":[{"type":"TOKENS_LIMIT","percentage":1,"nextResetTime":\(milliseconds(3_600))}]}
        """)
        XCTAssertEqual(quotas?.count, 1)
    }

    func testDropsEntriesThatFailValidationButKeepsTheResponse() {
        let quotas = parse("""
        {"code":200,"data":{"limits":[
          {"type":"TIME_LIMIT","percentage":1,"nextResetTime":\(milliseconds(3_600))},
          {"type":"TOKENS_LIMIT","percentage":120,"nextResetTime":\(milliseconds(3_600))},
          {"type":"TOKENS_LIMIT","percentage":10,"nextResetTime":\(milliseconds(-3_600))},
          {"type":"TOKENS_LIMIT","percentage":true,"nextResetTime":\(milliseconds(3_600))},
          {"type":"TOKENS_LIMIT","percentage":10},
          {"type":"TOKENS_LIMIT","percentage":7,"nextResetTime":\(milliseconds(3_600))}
        ]}}
        """)
        XCTAssertEqual(quotas?.map(\.remainingPercent), [93])
        XCTAssertEqual(parse("{\"data\":{\"limits\":[]}}")?.count, 0)
    }

    func testRejectsErrorCodesAndMalformedDocuments() {
        XCTAssertNil(parse("{\"code\":401,\"data\":{\"limits\":[]}}"))
        XCTAssertNil(parse("{\"code\":\"200\"}"))
        XCTAssertNil(parse("{\"data\":{}}"))
        XCTAssertNil(parse("[]"))
        XCTAssertNil(parse("not json"))
        XCTAssertNil(parse("{\"data\":{\"limits\":{\"type\":\"TOKENS_LIMIT\"}}}"))
    }

    func testMonthlyWindowHasItsOwnDisplayPreference() {
        let quotas = [
            QuotaSnapshot(id: "glm-china-5h", title: "5 小时", remaining: 0.8, resetText: "", provider: .glm, window: .fiveHour),
            QuotaSnapshot(id: "glm-china-monthly", title: "月", remaining: 0.5, resetText: "", provider: .glm, window: .monthly)
        ]
        let snapshot = DashboardSnapshot(
            planName: "Free", updatedText: "", periods: [], quotas: quotas, models: [], dailyUsage: [], channel: .glm
        )
        XCTAssertEqual(snapshot.visibleQuotas(in: QuotaDisplayScope([.glmFiveHour])).map(\.window), [.fiveHour])
        XCTAssertEqual(snapshot.visibleQuotas(in: QuotaDisplayScope([.glmMonthly])).map(\.window), [.monthly])
        XCTAssertTrue(snapshot.visibleQuotas(in: QuotaDisplayScope([.codexWeekly, .antigravityWeekly])).isEmpty)
        XCTAssertEqual(QuotaWindow.monthly.rawValue, "monthly")
    }
}

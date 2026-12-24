import Foundation
import AppKit
import SwiftUI
import XCTest
@testable import AgentVista

final class QuotaDisplayPreferencesTests: XCTestCase {
    func testCLIQuotaParserReadsIndependentWindowsAndDoesNotInventMissingOnes() {
        let fixture = """
        {"status":"SUCCESS","command":{"data":{"groups":[
          {"name":"Gemini Models","buckets":[
            {"id":"gemini-5h","window":"5h","remaining_fraction":0.65,"reset_time":"2023-11-15T00:00:00Z"},
            {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.57,"reset_time":"2023-11-20T00:00:00Z"}
          ]},
          {"name":"Third-party Models","buckets":[
            {"id":"3p-weekly","window":"weekly","remaining_fraction":0.20,"reset_time":"2023-11-20T00:00:00Z"}
          ]}
        ]}}}
        """
        let quotas = AntigravityCLIQuotaReader.parse(
            Data(fixture.utf8), observedAt: Date(timeIntervalSince1970: 1_700_000_000), calendar: .current
        )
        XCTAssertEqual(quotas?.map(\.id), ["agy-gemini-5h", "agy-gemini-7d", "agy-3p-7d"])
        XCTAssertEqual(quotas?.map(\.remainingPercent), [65, 57, 20])
        XCTAssertTrue(quotas?.allSatisfy { $0.observationSource == "AGY CLI 最近观测" } == true)
    }

    func testCLIQuotaParserRejectsBadStatusExpiredResetAndInvalidPercent() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertNil(AntigravityCLIQuotaReader.parse(Data("{\"status\":\"ERROR\"}".utf8), observedAt: now, calendar: .current))
        let fixture = """
        {"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[
          {"id":"gemini-5h","window":"5h","remaining_fraction":-0.1,"reset_time":"2023-11-15T00:00:00Z"},
          {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"2023-11-01T00:00:00Z"},
          {"id":"3p-weekly","window":"weekly","remaining_fraction":true,"reset_time":"2023-11-20T00:00:00Z"}
        ]}]}}}
        """
        XCTAssertEqual(AntigravityCLIQuotaReader.parse(Data(fixture.utf8), observedAt: now, calendar: .current)?.count, 0)
    }

    func testPlanInferenceRequiresACompleteValidGeminiWindowObservation() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func observation(_ buckets: String) -> AntigravityCLIQuotaObservation? {
            let fixture = """
            {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Gemini Models","buckets":[\(buckets)]}]}}}
            """
            return AntigravityCLIQuotaReader.parseObservation(Data(fixture.utf8), observedAt: now, calendar: .current)
        }
        let weekly = """
        {"id":"gemini-weekly","window":"weekly","remaining_fraction":0.5,"reset_time":"2023-11-20T00:00:00Z"}
        """
        let fiveHour = """
        {"id":"gemini-5h","window":"5h","remaining_fraction":0.8,"reset_time":"2023-11-15T00:00:00Z"}
        """
        let both = try XCTUnwrap(observation("\(fiveHour),\(weekly)")?.planInference)
        XCTAssertEqual(both.kind, .fiveHour)
        XCTAssertTrue(both.isCurrent(at: now))
        XCTAssertFalse(both.isCurrent(at: now.addingTimeInterval(600)))
        XCTAssertFalse(both.isCurrent(at: now.addingTimeInterval(-1)))
        XCTAssertEqual(observation(weekly)?.planInference?.kind, .weeklyOnly)
        XCTAssertNil(observation("")?.planInference)
        let soonReset = """
        {"id":"gemini-5h","window":"5h","remaining_fraction":0.8,"reset_time":"2023-11-14T22:14:00Z"}
        """
        XCTAssertEqual(observation(soonReset)?.planInference?.expiresAt, now.addingTimeInterval(40))

        let invalidFiveHour = """
        {"id":"gemini-5h","window":"5h","remaining_fraction":-1,"reset_time":"2023-11-15T00:00:00Z"}
        """
        let expiredFiveHour = """
        {"id":"gemini-5h","window":"5h","remaining_fraction":0.8,"reset_time":"2023-11-01T00:00:00Z"}
        """
        let unknownWindow = """
        {"id":"gemini-other","window":"5h","remaining_fraction":0.8}
        """
        XCTAssertNil(observation("\(invalidFiveHour),\(weekly)")?.planInference)
        XCTAssertNil(observation("\(expiredFiveHour),\(weekly)")?.planInference)
        XCTAssertNil(observation("\(unknownWindow),\(weekly)")?.planInference)
        XCTAssertNil(observation("\(weekly),\(weekly)")?.planInference)

        let otherPool = Data("""
        {"status":"SUCCESS","command":{"data":{"groups":[{"name":"Other","buckets":[
          {"id":"3p-weekly","window":"weekly","remaining_fraction":0.5}
        ]}]}}}
        """.utf8)
        XCTAssertNil(AntigravityCLIQuotaReader.parseObservation(otherPool, observedAt: now, calendar: .current)?.planInference)
    }

    func testModelListRecognizesAdvancedModelsWithoutTreatingMissingOrInvalidDataAsEvidence() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        func models(_ entries: String) -> AntigravityCLIModelObservation? {
            let fixture = """
            {"status":"SUCCESS","command":{"name":"models","data":{"models":[\(entries)]}}}
            """
            return AntigravityCLIQuotaReader.parseModels(Data(fixture.utf8), observedAt: now)
        }
        let advanced = models("{\"id\":\"gemini-4-neon-high\"},{\"id\":\"gemini-helium-low\"}")
        XCTAssertEqual(advanced?.hasAdvancedGeminiModel, true)
        XCTAssertEqual(models("{\"id\":\"gemini-4-carbon-xhigh\"}")?.hasAdvancedGeminiModel, true)
        XCTAssertEqual(models("{\"id\":\"gemini-helium-high\"}")?.hasAdvancedGeminiModel, false)
        XCTAssertEqual(models("{\"id\":\"gemini-4-neon-unknown\"}")?.hasAdvancedGeminiModel, false)
        XCTAssertNil(models(""))
        XCTAssertNil(models("{\"label\":\"missing ID\"}"))
        XCTAssertTrue(advanced?.isCurrent(at: now.addingTimeInterval(599)) == true)
        XCTAssertFalse(advanced?.isCurrent(at: now.addingTimeInterval(600)) == true)
    }

    func testCLIQuotaRunnerPassesArgumentsAndStopsHungCommand() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("agy-cli-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let executable = directory.appendingPathComponent("agy")
        let script = """
        #!/bin/sh
        if [ "$1" = "--output-format" ] && [ "$2" = "json" ] && [ "$3" = "models" ]; then
          cat <<'JSON'
        {"status":"SUCCESS","command":{"name":"models","data":{"models":[{"id":"gemini-4-neon-high"}]}}}
        JSON
          exit 0
        fi
        [ "$1" = "usage" ] && [ "$2" = "--json" ] || exit 1
        cat <<'JSON'
        {"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","window":"weekly","remaining_fraction":0.57,"reset_time":"2023-11-20T00:00:00Z"}]}]}}}
        JSON
        """
        try script.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let observedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let quotas = await AntigravityCLIQuotaReader.fetch(executable: executable, observedAt: observedAt, calendar: .current)
        XCTAssertEqual(quotas?.quotas.map(\.remainingPercent), [57])
        let models = await AntigravityCLIQuotaReader.fetchModels(executable: executable, observedAt: observedAt)
        XCTAssertEqual(models?.hasAdvancedGeminiModel, true)

        try "#!/bin/sh\nsleep 3\n".write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let started = Date()
        let timedOut = await AntigravityCLIQuotaReader.fetch(executable: executable, observedAt: observedAt, calendar: .current, timeout: 0.2)
        XCTAssertNil(timedOut)
        XCTAssertLessThan(Date().timeIntervalSince(started), 2)
    }

    func testOrcaQuotaReaderSelectsOnlyDefaultAntigravitySeriesAndKeepsPoolsSeparate() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("quota-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let fixture = """
        {"version":1,"series":{
          "local|antigravity|default|gemini-5h":{"windowMinutes":300,"points":[[1699999000,20,1700007200],[1699999900,35,1700007200]]},
          "local|antigravity|default|gemini-weekly":{"windowMinutes":10080,"points":[[1699999900,43,1700500000]]},
          "local|antigravity|default|3p-weekly":{"windowMinutes":10080,"points":[[1699999900,80,1700500000]]},
          "local|antigravity|other|gemini-5h":{"windowMinutes":300,"points":[[1699999990,99,1700007200]]},
          "local|codex|default|gemini-weekly":{"arbitrary":"ignored"}
        }}
        """
        try fixture.write(to: url, atomically: true, encoding: .utf8)
        let quotas = OrcaQuotaReader.read(at: url, now: Date(timeIntervalSince1970: 1_700_000_000), calendar: .current)
        XCTAssertEqual(quotas.map(\.id), ["agy-gemini-5h", "agy-gemini-7d", "agy-3p-7d"])
        XCTAssertEqual(quotas.map(\.remainingPercent), [65, 57, 20])
        XCTAssertEqual(quotas.map(\.window), [.fiveHour, .weekly, .weekly])
        XCTAssertTrue(quotas.allSatisfy { $0.observationSource == "Orca 默认记录（账户未确认）" })
        XCTAssertEqual(quotas.first?.observedAt, Date(timeIntervalSince1970: 1_699_999_900))
    }

    func testOrcaQuotaReaderRejectsExpiredFutureAndInvalidObservations() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("quota-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let cases = [
            ("300", "[1699999900,20,1699999999]"),
            ("300", "[1700000001,20,1700007200]"),
            ("300", "[1699999900,101,1700007200]"),
            ("300", "[1699999900,-1,1700007200]"),
            ("300", "[1699999900,20,null]"),
            ("10080", "[1699999900,20,1700007200]"),
            ("300", "[1699999900,true,1700007200]")
        ]
        for (minutes, point) in cases {
            let fixture = "{\"version\":1,\"series\":{\"local|antigravity|default|gemini-5h\":{\"windowMinutes\":\(minutes),\"points\":[\(point)]}}}"
            try fixture.write(to: url, atomically: true, encoding: .utf8)
            XCTAssertTrue(OrcaQuotaReader.read(at: url, now: now, calendar: .current).isEmpty, "Invalid point \(point)")
        }
        try "{\"version\":2,\"series\":{}}".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertTrue(OrcaQuotaReader.read(at: url, now: now, calendar: .current).isEmpty)
        try "{".write(to: url, atomically: true, encoding: .utf8)
        XCTAssertTrue(OrcaQuotaReader.read(at: url, now: now, calendar: .current).isEmpty)
    }

    func testCollectionDefaultsAndOverride() {
        let suite = "AntigravityCollectionPreferences-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertTrue(AntigravityPreferences.load(from: defaults).isCollectionEnabled)
        defaults.set(false, forKey: AppPreferenceKeys.antigravityCollectionEnabled)
        XCTAssertFalse(AntigravityPreferences.load(from: defaults).isCollectionEnabled)
    }

    func testAntigravityPlanPreferencePersistsManualSelectionAndDoesNotGuessUnknownPlan() {
        let suite = "AntigravityPlanPreferences-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(AntigravityPlanPreference.load(from: defaults), .unspecified)
        XCTAssertEqual(AntigravityPlanPreference.load(from: defaults).providerLabel("Antigravity"), "Antigravity")

        defaults.set(AntigravityPlanPreference.pro.rawValue, forKey: AppPreferenceKeys.antigravityPlan)
        XCTAssertEqual(AntigravityPlanPreference.load(from: defaults), .pro)
        XCTAssertEqual(AntigravityPlanPreference.load(from: defaults).providerLabel("AGY"), "AGY · Google AI Pro（手动）")
        XCTAssertTrue(AntigravityPreferences.load(from: defaults).isCollectionEnabled)

        defaults.set("future-plan", forKey: AppPreferenceKeys.antigravityPlan)
        XCTAssertEqual(AntigravityPlanPreference.load(from: defaults), .unspecified)
    }

    func testAntigravityPlanPickerShowsReferencePricesAndBillingTerms() {
        let expectedPrices: [(AntigravityPlanPreference, String)] = [
            (.free, "$0/月"),
            (.plus, "$4.99/月"),
            (.pro, "$19.99/月"),
            (.ultra5x, "$99.99/月"),
            (.ultra20x, "$199.99/月"),
            (.teamStandard, "年付 $20/席/月起"),
            (.teamPremium, "年付 $100/席/月起"),
            (.enterprise, "年付 $30/席/月起")
        ]
        for (plan, price) in expectedPrices {
            XCTAssertTrue(plan.pickerTitle.contains(price), "\(plan.title) 缺少参考价格")
            XCTAssertTrue(plan.detail.contains(price), "\(plan.title) 缺少已选套餐价格")
        }
        XCTAssertTrue(AntigravityPlanPreference.teamStandard.detail.contains("月付 $25/席/月"))
        XCTAssertTrue(AntigravityPlanPreference.teamPremium.detail.contains("月付 $125/席/月"))
        XCTAssertTrue(AntigravityPlanPreference.enterprise.detail.contains("月付 $35/席/月起"))
        XCTAssertTrue(AntigravityPlanPreference.enterprise.detail.contains("按量计费"))
        XCTAssertTrue(AntigravityPlanPreference.proTrial.pickerTitle.contains("试用价因活动而异"))
        XCTAssertTrue(AntigravityPlanPreference.other.pickerTitle.contains("价格因方案而异"))
        XCTAssertEqual(AntigravityPlanPreference.unspecified.pickerTitle, "自动推测")
        XCTAssertEqual(AntigravityPlanPreference.pro.providerLabel("AGY"), "AGY · Google AI Pro（手动）")
    }

    func testManualPlanOverridesCurrentInferenceAndStaleInferenceIsNotShown() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let inference = AntigravityPlanInference(kind: .advancedModel, observedAt: now, expiresAt: now.addingTimeInterval(600))
        XCTAssertEqual(
            AntigravityPlanPreference.unspecified.providerLabel("AGY", inference: inference, at: now),
            "AGY · 可能为 Pro / Ultra（AGY CLI 模型推测）"
        )
        XCTAssertTrue(AntigravityPlanPreference.unspecified.detail(inference: inference, at: now).contains("模型列表"))
        XCTAssertEqual(
            AntigravityPlanPreference.plus.providerLabel("AGY", inference: inference, at: now),
            "AGY · Google AI Plus（手动）"
        )
        XCTAssertFalse(AntigravityPlanPreference.plus.detail(inference: inference, at: now).contains("模型列表"))
        XCTAssertEqual(AntigravityPlanPreference.unspecified.providerLabel("AGY", inference: inference, at: now.addingTimeInterval(600)), "AGY")
        XCTAssertEqual(AntigravityPlanPreference.unspecified.detail(inference: inference, at: now.addingTimeInterval(600)), AntigravityPlanPreference.unspecified.detail)
    }

    func testQuotaPreferencesAreIndependentAndPreserveExistingDefaults() {
        let suite = "QuotaDisplayPreferences-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(MenuBarLabelConfiguration.load(from: defaults), .standard)
        defaults.set(true, forKey: AppPreferenceKeys.showsFiveHourQuota)
        defaults.set(false, forKey: AppPreferenceKeys.showsWeeklyQuota)
        let configuration = MenuBarLabelConfiguration.load(from: defaults)
        XCTAssertTrue(configuration.showsFiveHour)
        XCTAssertFalse(configuration.showsWeekly)
        XCTAssertTrue(configuration.showsLivePreview)
    }

    func testMenuBarGroupsQuotasBySelectedProviderEvenWhenOneHasNoData() {
        let quotas = [
            QuotaSnapshot(id: "agy-gemini-5h", title: "5 小时额度", remaining: 0.6, resetText: "稍后",
                          provider: .antigravity, window: .fiveHour),
            QuotaSnapshot(id: "7d", title: "7 天额度", remaining: 0.9, resetText: "稍后"),
            QuotaSnapshot(id: "agy-gemini-7d", title: "7 天额度", remaining: 0.5, resetText: "稍后",
                          provider: .antigravity, window: .weekly)
        ]

        let both = MenuBarQuotaGroup.groups(channel: .all, quotas: quotas)
        XCTAssertEqual(both.map(\.provider), [.codex, .antigravity])
        XCTAssertEqual(both[0].quotas.map(\.id), ["7d"])
        XCTAssertEqual(both[1].quotas.map(\.id), ["agy-gemini-5h", "agy-gemini-7d"])

        let codexOnly = MenuBarQuotaGroup.groups(channel: .codex, quotas: quotas)
        XCTAssertEqual(codexOnly.map(\.provider), [.codex])
        XCTAssertEqual(codexOnly[0].quotas.map(\.id), ["7d"])
        let antigravityOnly = MenuBarQuotaGroup.groups(channel: .antigravity, quotas: [])
        XCTAssertEqual(antigravityOnly.map(\.provider), [.antigravity])
        XCTAssertTrue(antigravityOnly[0].quotas.isEmpty)
        XCTAssertTrue(MenuBarQuotaGroup.groups(channel: .noneSelected, quotas: quotas).isEmpty)
    }

    func testDashboardQuotaPresentationSharesPreferencesMissingWindowsAndPlanLabels() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let snapshot = DashboardSnapshot(
            planName: "Plus", updatedText: "", periods: [],
            quotas: [
                QuotaSnapshot(id: "7d", title: "7 天", remaining: 0.8, resetText: ""),
                QuotaSnapshot(id: "agy-5h", title: "5 小时", remaining: 0.6, resetText: "",
                              provider: .antigravity, window: .fiveHour)
            ],
            models: [], dailyUsage: []
        )
        func display(_ fiveHour: Bool, _ weekly: Bool) -> DashboardQuotaPresentation {
            DashboardQuotaPresentation(
                snapshot: snapshot, showsFiveHour: fiveHour, showsWeekly: weekly, antigravityPlan: .pro
            )
        }
        let all = display(true, true)
        XCTAssertEqual(all.groups.map(\.provider), [.codex, .antigravity])
        XCTAssertEqual(all.missingWeeklyText, "AGY 7d 暂无额度数据")
        XCTAssertFalse(all.showsIdentity)
        XCTAssertEqual(all.title(for: .codex, at: now), "Codex · Plus")
        XCTAssertEqual(all.title(for: .antigravity, at: now),
                       AntigravityPlanPreference.pro.providerLabel("Antigravity", inference: nil, at: now))
        XCTAssertEqual(display(false, true).visibleQuotas.map(\.id), ["7d"])
        XCTAssertNil(display(true, false).missingWeeklyText)
        let hidden = display(false, false)
        XCTAssertTrue(hidden.visibleQuotas.isEmpty)
        XCTAssertEqual(hidden.unavailableText, "额度显示已关闭")
    }

    func testDashboardQuotaGroupsPreserveProvidersWindowsAndOverflowDetails() {
        let quotas = [
            QuotaSnapshot(id: "agy-gemini-5h", title: "5 小时", remaining: 0.6, resetText: "稍后",
                          provider: .antigravity, window: .fiveHour, group: "Gemini"),
            QuotaSnapshot(id: "7d", title: "7 天", remaining: 0.9, resetText: "稍后"),
            QuotaSnapshot(id: "agy-gemini-7d", title: "7 天", remaining: 0.5, resetText: "稍后",
                          provider: .antigravity, window: .weekly, group: "Gemini"),
            QuotaSnapshot(id: "agy-3p-7d", title: "7 天", remaining: 0.2, resetText: "稍后",
                          provider: .antigravity, window: .weekly, group: "Third-party")
        ]
        let snapshot = DashboardSnapshot(
            planName: "Pro", updatedText: "", periods: [], quotas: quotas, models: [], dailyUsage: []
        )
        let groups = DashboardQuotaGroup.groups(
            channel: .all, quotas: snapshot.visibleQuotas(showsFiveHour: true, showsWeekly: true), showsWeekly: true
        )

        XCTAssertEqual(groups.map(\.provider), [.codex, .antigravity])
        XCTAssertEqual(groups[0].quotas.map(\.id), ["7d"])
        XCTAssertEqual(groups[1].quotas.map(\.id), ["agy-gemini-5h", "agy-3p-7d", "agy-gemini-7d"])
        XCTAssertEqual(groups[1].limited(to: 2).quotas.map(\.id), ["agy-gemini-5h", "agy-3p-7d"])
        XCTAssertEqual(groups[1].itemCount, 3, "The full group remains available to the popover")

        let weeklyOnly = DashboardQuotaGroup.groups(
            channel: .antigravity, quotas: snapshot.visibleQuotas(showsFiveHour: false, showsWeekly: true), showsWeekly: true
        )
        XCTAssertEqual(weeklyOnly.map(\.provider), [.antigravity])
        XCTAssertEqual(weeklyOnly[0].quotas.map(\.id), ["agy-3p-7d", "agy-gemini-7d"])
        XCTAssertTrue(DashboardQuotaGroup.groups(channel: .noneSelected, quotas: quotas, showsWeekly: true).isEmpty)
    }

    func testDashboardQuotaGroupsOmitMissingFiveHourAndRetainMissingWeeklyInDetails() {
        let fiveHour = QuotaSnapshot(id: "agy-5h", title: "5 小时", remaining: 0.5, resetText: "稍后",
                                     provider: .antigravity, window: .fiveHour)
        let groups = DashboardQuotaGroup.groups(channel: .antigravity, quotas: [fiveHour], showsWeekly: true)
        XCTAssertEqual(groups[0].unavailableText, "7d 暂无额度数据")
        XCTAssertNil(groups[0].limited(to: 1).unavailableText)
        XCTAssertEqual(groups[0].limited(to: 2).unavailableText, "7d 暂无额度数据")

        XCTAssertTrue(DashboardQuotaGroup.groups(channel: .antigravity, quotas: [], showsWeekly: false).isEmpty)
        let missingWeekly = DashboardQuotaGroup.groups(channel: .antigravity, quotas: [], showsWeekly: true)
        XCTAssertEqual(missingWeekly[0].unavailableText, "7d 暂无额度数据")
    }

    @MainActor
    func testMenuBarPopoverFitsContentAndRespectsScreenHeight() async throws {
        func fittedHeight(screenHeight: CGFloat) async throws -> CGFloat {
            let host = NSHostingView(rootView: MenuBarAdaptiveScrollView(screenHeight: screenHeight) {
                VStack(spacing: 10) {
                    Color.clear.frame(height: 200)
                    Color.clear.frame(height: 180)
                    Color.clear.frame(height: 100)
                }
            }.frame(width: 390))
            host.layoutSubtreeIfNeeded()
            _ = host.fittingSize
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
            return host.fittingSize.height
        }

        let fullHeight = try await fittedHeight(screenHeight: 1_000)
        let constrainedHeight = try await fittedHeight(screenHeight: 480)
        XCTAssertEqual(fullHeight, 500, accuracy: 1, "The content should fit without clipping")
        XCTAssertEqual(constrainedHeight, 300, accuracy: 1, "A short screen should limit the scroll viewport")
    }

    @MainActor
    func testNativePopoverTracksContentHeightAfterLayout() async throws {
        let content = PopoverTestContentState()
        let popover = NSPopover()
        let hostingController = NSHostingController(rootView: MenuBarAdaptiveScrollView(
            screenHeight: 1_000, onHeightChange: { [weak popover] in MenuBarPopoverSizing.scheduleUpdate(popover) }
        ) {
            PopoverTestContent(state: content)
        })
        popover.contentViewController = hostingController
        hostingController.view.layoutSubtreeIfNeeded()
        popover.contentSize = hostingController.view.fittingSize
        try await Task.sleep(for: .milliseconds(150))
        hostingController.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(popover.contentSize.height, 200, accuracy: 1)

        content.height = 500
        try await Task.sleep(for: .milliseconds(150))
        hostingController.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(popover.contentSize.height, 500, accuracy: 1)

        content.height = 120
        try await Task.sleep(for: .milliseconds(150))
        hostingController.view.layoutSubtreeIfNeeded()
        XCTAssertEqual(popover.contentSize.height, 120, accuracy: 1)
    }
}

@MainActor
@Observable
private final class PopoverTestContentState {
    var height: CGFloat = 200
}

private struct PopoverTestContent: View {
    let state: PopoverTestContentState

    var body: some View {
        Color.clear.frame(width: 390, height: state.height)
    }
}

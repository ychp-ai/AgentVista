import Foundation
import AppKit
import SwiftUI
import XCTest
@testable import AgentVista

final class QuotaDisplayPreferencesTests: XCTestCase {
    @MainActor
    func testServiceIconsAndProviderMappings() throws {
        XCTAssertEqual(SubscriptionService(account: .glm), SubscriptionService(provider: .glm))
        XCTAssertEqual(SubscriptionService(account: .deepSeek), .deepSeek)
        for provider in QuotaProvider.allCases {
            XCTAssertEqual(SubscriptionService(provider: provider).options.first?.provider, provider)
        }
        for name in ["CodexIcon", "AntigravityIcon", "GLMIcon", "DeepSeekIcon"] {
            let image = try XCTUnwrap(NSImage(named: name), "Missing service icon: \(name)")
            XCTAssertTrue(image.isValid)
            XCTAssertFalse(image.isTemplate)
        }
    }

    func testEachServiceOwnsItsDisplayRowsAndPricing() throws {
        XCTAssertEqual(SubscriptionService.allCases.map(\.title), ["Codex", "Antigravity", "GLM Coding Plan", "DeepSeek"])
        XCTAssertEqual(SubscriptionService.allCases.flatMap(\.options), QuotaDisplayOption.allCases)
        for service in SubscriptionService.allCases {
            for currency in service.currencies {
                let rows = service.prices(in: currency)
                XCTAssertFalse(rows.isEmpty)
                XCTAssertEqual(Set(rows.map(\.id)).count, rows.count)
                let prefix = switch service {
                case .codex: "gpt-"
                case .antigravity: "gemini-"
                case .glm: "GLM-"
                case .deepSeek: "deepseek-"
                }
                XCTAssertTrue(rows.allSatisfy { $0.model.hasPrefix(prefix) })
                XCTAssertEqual(service.pricingURL(for: currency).scheme, "https")
            }
        }
    }

    func testPublishedPricesMatchDashboardIncludingGeminiChangeAndSparkReference() throws {
        let codex = SubscriptionService.codex.prices(in: .usd)
        let agy = SubscriptionService.antigravity.prices(in: .usd)
        XCTAssertEqual(Set((codex + agy).map(\.id)), Set(ModelPricingCatalog.listedModelIDs))
        XCTAssertEqual(codex.filter(\.approximate).map(\.id), ["gpt-5.3-codex-spark"])
        XCTAssertTrue(SubscriptionService.codex.prices(in: .cny).isEmpty)
        for date in [Date(timeIntervalSince1970: 1_798_761_599), Date(timeIntervalSince1970: 1_798_761_600)] {
            for service in [SubscriptionService.codex, .antigravity] {
                for row in service.prices(in: .usd, asOf: date) {
                    let rule = try XCTUnwrap(ModelPricingCatalog.rule(for: row.model, asOf: date))
                    XCTAssertEqual(row.input, rule.inputPerMillionUSD)
                    XCTAssertEqual(row.cached, rule.cachedInputPerMillionUSD)
                    XCTAssertEqual(row.output, rule.outputPerMillionUSD)
                }
            }
        }
    }

    func testRegionalRatesUseIndependentTablesAndKeepSubCentPrecision() {
        XCTAssertEqual(SubscriptionService.glm.prices(in: .cny).first?.input, 8)
        XCTAssertEqual(SubscriptionService.glm.prices(in: .usd).first?.input, 1.4)
        XCTAssertEqual(SubscriptionService.glm.pricingURL(for: .cny).host, "docs.bigmodel.cn")
        XCTAssertEqual(SubscriptionService.glm.pricingURL(for: .usd).host, "docs.z.ai")
        XCTAssertEqual(SubscriptionService.deepSeek.prices(in: .cny).map(\.output), [4, 8, 13.5, 27])
        XCTAssertEqual(SubscriptionService.deepSeek.prices(in: .usd).map(\.cached), [0.003, 0.006, 0.022, 0.044])
        XCTAssertEqual(PricingCurrency.usd.label(for: 0.003, approximate: false), "$0.003")
        XCTAssertEqual(PricingCurrency.cny.label(for: 0.02, approximate: false), "¥0.02")
    }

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
        // Before the split keys are written, the previous global toggles still decide.
        defaults.set(true, forKey: AppPreferenceKeys.showsFiveHourQuota)
        defaults.set(false, forKey: AppPreferenceKeys.showsWeeklyQuota)
        let configuration = MenuBarLabelConfiguration.load(from: defaults)
        XCTAssertEqual(configuration.quotaScope, QuotaDisplayScope([.antigravityFiveHour, .glmFiveHour, .deepSeekBalance]))
        XCTAssertTrue(configuration.showsLivePreview)

        // Once a split key is written it wins over the legacy value.
        defaults.set(false, forKey: "menuBar.quotas.codexWeekly")
        XCTAssertEqual(MenuBarLabelConfiguration.load(from: defaults).quotaScope[.codexWeekly], false)
        defaults.set(true, forKey: "menuBar.quotas.codexWeekly")
        XCTAssertEqual(MenuBarLabelConfiguration.load(from: defaults).quotaScope[.codexWeekly], true)
    }

    @MainActor
    func testEachQuotaToggleWritesOneStableKeyAndLeavesOtherSurfaceAlone() throws {
        let suite = "QuotaDisplayBindings-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let names = ["codexWeekly", "antigravityFiveHour", "antigravityWeekly", "glmFiveHour", "glmMonthly", "deepSeekBalance"]
        XCTAssertEqual(QuotaDisplayOption.allCases.map(\.rawValue), names)
        for surface in QuotaDisplaySurface.allCases {
            let other: QuotaDisplaySurface = surface == .dashboard ? .menuBar : .dashboard
            let prefix = surface == .dashboard ? "dashboard.quotas." : "menuBar.quotas."
            for option in QuotaDisplayOption.allCases {
                let preferences = QuotaDisplayPreferences(surface, store: defaults)
                XCTAssertEqual(preferences.wrappedValue, .all)
                preferences.binding(for: option).wrappedValue = false
                XCTAssertEqual(defaults.persistentDomain(forName: suite) as? [String: Bool], [prefix + option.rawValue: false])
                let expected = QuotaDisplayScope(Set(QuotaDisplayOption.allCases).subtracting([option]))
                XCTAssertEqual(QuotaDisplayScope.load(surface, from: defaults), expected)
                XCTAssertEqual(QuotaDisplayPreferences(surface, store: defaults).wrappedValue, expected)
                XCTAssertEqual(QuotaDisplayScope.load(other, from: defaults), .all)
                XCTAssertEqual(MenuBarLabelConfiguration.load(from: defaults).quotaScope, surface == .menuBar ? expected : .all)
                defaults.removeObject(forKey: prefix + option.rawValue)
            }
        }
    }

    func testLegacyFallbackAndPartialMigrationKeepMonthlyIndependentOfWeekly() throws {
        let suite = "QuotaDisplayUpgrade-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: AppPreferenceKeys.showsWeeklyQuota)
        defaults.set(true, forKey: "dashboard.quotas.piMonthly")
        defaults.set(true, forKey: "menuBar.quotas.antigravityWeekly")
        let dashboard = QuotaDisplayScope([.antigravityFiveHour, .glmFiveHour, .glmMonthly, .deepSeekBalance])
        let menuBar = QuotaDisplayScope([.antigravityFiveHour, .glmFiveHour, .antigravityWeekly, .deepSeekBalance])
        XCTAssertEqual(QuotaDisplayScope.load(.dashboard, from: defaults), dashboard)
        XCTAssertEqual(QuotaDisplayScope.load(.menuBar, from: defaults), menuBar)
        AppIdentityMigration.migrateQuotaScopeDefaults(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "dashboard.quotas.glmFiveHour"))
        defaults.set(true, forKey: AppPreferenceKeys.showsWeeklyQuota)
        AppIdentityMigration.migrateQuotaScopeDefaults(defaults: defaults)
        XCTAssertEqual(QuotaDisplayScope.load(.dashboard, from: defaults), dashboard)
        XCTAssertEqual(MenuBarLabelConfiguration.load(from: defaults).quotaScope, menuBar)
    }

    @MainActor
    func testOpenViewsObserveQuotaChangesOnlyForTheirOwnSurface() async throws {
        let suite = "QuotaDisplayObservation-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        var dashboard: QuotaDisplayScope?
        var menuBar: QuotaDisplayScope?
        let host = NSHostingView(rootView: VStack {
            QuotaScopeProbe(preferences: .init(.dashboard, store: defaults)) { dashboard = $0 }
            QuotaScopeProbe(preferences: .init(.menuBar, store: defaults)) { menuBar = $0 }
        })
        func waitForViews(_ ready: () -> Bool) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                _ = host.fittingSize
                if ready() { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTFail("The open views did not receive the updated quota preferences")
        }
        try await waitForViews { dashboard == .all && menuBar == .all }
        let settings = QuotaDisplayPreferences(.menuBar, store: defaults)
        settings.binding(for: .glmMonthly).wrappedValue = false
        try await waitForViews { menuBar?[.glmMonthly] == false }
        XCTAssertEqual(dashboard, .all)
        XCTAssertEqual(menuBar, MenuBarLabelConfiguration.load(from: defaults).quotaScope)
        defaults.set(false, forKey: "dashboard.quotas.antigravityFiveHour")
        try await waitForViews { dashboard?[.antigravityFiveHour] == false }
        XCTAssertEqual(menuBar?[.antigravityFiveHour], true)
        XCTAssertEqual(dashboard?[.glmMonthly], true)
    }

    func testQuotaDisplayScopeMapsProviderWindows() {
        let codexWeekly = QuotaSnapshot(id: "7d", title: "7 天", remaining: 0.8, resetText: "")
        let agyFiveHour = QuotaSnapshot(id: "agy-5h", title: "5 小时", remaining: 0.6, resetText: "",
                                        provider: .antigravity, window: .fiveHour)
        let agyWeekly = QuotaSnapshot(id: "agy-7d", title: "7 天", remaining: 0.5, resetText: "",
                                      provider: .antigravity, window: .weekly)
        let glmFiveHour = QuotaSnapshot(id: "glm-5h", title: "5 小时", remaining: 0.4, resetText: "",
                                        provider: .glm, window: .fiveHour)
        let glmMonthly = QuotaSnapshot(id: "glm-monthly", title: "月", remaining: 0.3, resetText: "",
                                       provider: .glm, window: .monthly)
        let quotas = [codexWeekly, agyFiveHour, agyWeekly, glmFiveHour, glmMonthly]

        func visible(_ scope: QuotaDisplayScope) -> Set<String> {
            Set(quotas.filter { scope.includes($0) }.map(\.id))
        }
        XCTAssertEqual(visible(.all), Set(quotas.map(\.id)))
        XCTAssertFalse(QuotaDisplayScope.none.includesAny(in: .all))
        XCTAssertEqual(visible(QuotaDisplayScope([.codexWeekly, .antigravityWeekly, .glmMonthly])), ["7d", "agy-7d", "glm-monthly"])
        XCTAssertEqual(visible(QuotaDisplayScope([.antigravityFiveHour, .glmFiveHour])), ["agy-5h", "glm-5h"])
        // The monthly toggle is independent of the weekly one.
        XCTAssertEqual(visible(QuotaDisplayScope([.codexWeekly, .antigravityWeekly])), ["7d", "agy-7d"])
        XCTAssertEqual(visible(QuotaDisplayScope([.glmMonthly])), ["glm-monthly"])
        XCTAssertEqual(visible(QuotaDisplayScope([.antigravityFiveHour])), ["agy-5h"])
    }

    @MainActor
    func testDashboardAndPopoverCardsFollowDashboardSwitchesWhileOpen() async throws {
        let suite = "PopoverQuotaScope-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let snapshot = DashboardSnapshot(
            planName: "Pro", updatedText: "", periods: [],
            quotas: [
                QuotaSnapshot(id: "7d", title: "7 天", remaining: 0.8, resetText: ""),
                QuotaSnapshot(id: "agy-7d", title: "7 天", remaining: 0, resetText: "",
                              provider: .antigravity, window: .weekly),
                QuotaSnapshot(id: "glm-5h", title: "5 小时", remaining: 0.4, resetText: "",
                              provider: .glm, window: .fiveHour),
                QuotaSnapshot(id: "glm-monthly", title: "月", remaining: 0.3, resetText: "",
                              provider: .glm, window: .monthly)
            ],
            deepSeekBalance: DeepSeekBalance(
                amounts: [.init(currency: "CNY", total: "8.46")], isAvailable: true, observedAt: .now
            ),
            models: [], dailyUsage: []
        )
        let visible: Set<QuotaDisplayOption> = [.codexWeekly, .antigravityWeekly, .glmMonthly, .deepSeekBalance]
        for option in QuotaDisplayOption.allCases {
            defaults.set(visible.contains(option), forKey: QuotaDisplaySurface.dashboard.key(for: option))
            defaults.set(!visible.contains(option), forKey: QuotaDisplaySurface.menuBar.key(for: option))
        }
        var rows: [String]?
        let host = NSHostingView(rootView: DashboardQuotaCardsProbe(snapshot: snapshot) {
            rows = $0
        }.defaultAppStorage(defaults))
        func waitForRows(_ expected: [String]) async throws {
            for _ in 0..<100 {
                host.layoutSubtreeIfNeeded()
                _ = host.fittingSize
                if rows == expected { return }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(rows, expected)
        }

        try await waitForRows(["7d", "glm-monthly", "DeepSeek", "agy-7d"])
        XCTAssertFalse(MenuBarLabelConfiguration.load(from: defaults).quotaScope[.deepSeekBalance])
        defaults.set(false, forKey: "dashboard.quotas.deepSeekBalance")
        defaults.set(false, forKey: "dashboard.quotas.codexWeekly")
        try await waitForRows(["glm-monthly", "agy-7d"])
        defaults.set(true, forKey: "menuBar.quotas.deepSeekBalance")
        defaults.set(true, forKey: "dashboard.quotas.glmFiveHour")
        try await waitForRows(["glm-5h", "glm-monthly", "agy-7d"])
        for option in QuotaDisplayOption.allCases {
            defaults.set(false, forKey: QuotaDisplaySurface.dashboard.key(for: option))
        }
        try await waitForRows([])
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
        func display(_ scope: QuotaDisplayScope) -> DashboardQuotaPresentation {
            DashboardQuotaPresentation(
                snapshot: snapshot, quotaScope: scope, antigravityPlan: .pro
            )
        }
        let all = display(.all)
        XCTAssertEqual(all.groups.map(\.provider), [.codex, .antigravity])
        XCTAssertEqual(all.missingWeeklyText, "AGY 7d 暂无额度数据")
        XCTAssertFalse(all.showsIdentity)
        XCTAssertEqual(all.title(for: .codex, at: now), "Codex · Plus")
        XCTAssertEqual(all.title(for: .antigravity, at: now),
                       AntigravityPlanPreference.pro.providerLabel("Antigravity", inference: nil, at: now))
        XCTAssertEqual(display(QuotaDisplayScope([.codexWeekly, .antigravityWeekly])).visibleQuotas.map(\.id), ["7d"])
        XCTAssertNil(display(QuotaDisplayScope([.antigravityFiveHour])).missingWeeklyText)
        let hidden = display(.none)
        XCTAssertTrue(hidden.visibleQuotas.isEmpty)
        XCTAssertEqual(hidden.unavailableText, "额度显示已关闭")

        let codexOnlySnapshot = DashboardSnapshot(
            planName: "Plus", updatedText: "", periods: [], quotas: [], models: [], dailyUsage: [], channel: .codex
        )
        let codexHidden = DashboardQuotaPresentation(
            snapshot: codexOnlySnapshot,
            quotaScope: QuotaDisplayScope([.antigravityFiveHour, .antigravityWeekly, .glmFiveHour, .glmMonthly]),
            antigravityPlan: .unspecified
        )
        XCTAssertEqual(codexHidden.unavailableText, "额度显示已关闭")

        let glmOnlySnapshot = DashboardSnapshot(
            planName: "Free", updatedText: "", periods: [], quotas: [], models: [], dailyUsage: [], channel: .glm
        )
        XCTAssertEqual(
            DashboardQuotaPresentation(snapshot: glmOnlySnapshot, quotaScope: .all, antigravityPlan: .unspecified, glmEnabled: false).unavailableText,
            "额度显示已关闭"
        )
        XCTAssertEqual(
            DashboardQuotaPresentation(snapshot: glmOnlySnapshot, quotaScope: .all, antigravityPlan: .unspecified, glmEnabled: true).unavailableText,
            "暂无 GLM 额度数据"
        )
    }

    func testDashboardQuotaListIncludesEveryEnabledWindow() {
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
            channel: .all, quotas: snapshot.visibleQuotas(in: .all), scope: .all
        )

        XCTAssertEqual(groups.map(\.provider), [.codex, .antigravity])
        XCTAssertEqual(groups[0].quotas.map(\.id), ["7d"])
        XCTAssertEqual(groups[1].quotas.map(\.id), ["agy-gemini-5h", "agy-3p-7d", "agy-gemini-7d"])
        let display = DashboardQuotaPresentation(snapshot: snapshot, quotaScope: .all, antigravityPlan: .free)
        XCTAssertEqual(display.cards.flatMap(\.windows), ["7d", "agy-gemini-5h", "agy-3p-7d", "agy-gemini-7d"])

        let scope = QuotaDisplayScope([.antigravityWeekly])
        let weeklyOnly = DashboardQuotaGroup.groups(
            channel: .antigravity, quotas: snapshot.visibleQuotas(in: scope), scope: scope
        )
        XCTAssertEqual(weeklyOnly.map(\.provider), [.antigravity])
        XCTAssertEqual(weeklyOnly[0].quotas.map(\.id), ["agy-3p-7d", "agy-gemini-7d"])
        XCTAssertTrue(DashboardQuotaGroup.groups(channel: .noneSelected, quotas: quotas, scope: .all).isEmpty)
    }

    func testDashboardMovesExhaustedWindowsAfterAllLiveCardsWithoutHidingBalances() {
        let quotas = [
            QuotaSnapshot(id: "7d", title: "7 天", remaining: 0, resetText: ""),
            QuotaSnapshot(id: "agy-5h", title: "5 小时", remaining: 0, resetText: "",
                          provider: .antigravity, window: .fiveHour),
            QuotaSnapshot(id: "agy-7d", title: "7 天", remaining: 0.2, resetText: "",
                          provider: .antigravity, window: .weekly),
            QuotaSnapshot(id: "glm-5h", title: "5 小时", remaining: 0.0001, resetText: "",
                          provider: .glm, window: .fiveHour),
            QuotaSnapshot(id: "glm-monthly", title: "月", remaining: 0.8, resetText: "",
                          provider: .glm, window: .monthly)
        ]
        func cards(usd: String, scope: QuotaDisplayScope = .all) -> [DashboardQuotaCard] {
            let balance = DeepSeekBalance(amounts: [
                .init(currency: "CNY", total: "-1.00"), .init(currency: "USD", total: usd)
            ], isAvailable: false, observedAt: .now)
            let snapshot = DashboardSnapshot(planName: "Pro", updatedText: "", periods: [], quotas: quotas,
                                             deepSeekBalance: balance, models: [], dailyUsage: [])
            return DashboardQuotaPresentation(snapshot: snapshot, quotaScope: scope, antigravityPlan: .free).cards
        }

        let active = cards(usd: "0.000001")
        XCTAssertEqual(active.flatMap(\.windows), ["agy-7d", "glm-monthly", "DeepSeek", "7d", "agy-5h", "glm-5h"])
        XCTAssertEqual(Set(active.map(\.id)).count, active.count)
        XCTAssertEqual(cards(usd: "0.00").flatMap(\.windows),
                       ["agy-7d", "glm-monthly", "7d", "agy-5h", "glm-5h", "DeepSeek"])
        XCTAssertEqual(cards(usd: "1", scope: .init([.codexWeekly, .glmMonthly])).flatMap(\.windows), ["glm-monthly", "7d"])
        XCTAssertTrue(cards(usd: "1", scope: .none).isEmpty)
    }

    func testDashboardOrdersMissingProvidersAndMissingWindowsAfterPositiveBalances() {
        let fiveHour = QuotaSnapshot(id: "agy-5h", title: "5 小时", remaining: 0.6, resetText: "",
                                     provider: .antigravity, window: .fiveHour)
        let balance = DeepSeekBalance(amounts: [.init(currency: "CNY", total: "2.00")], isAvailable: true, observedAt: .now)
        let snapshot = DashboardSnapshot(planName: "Pro", updatedText: "", periods: [], quotas: [fiveHour],
                                         deepSeekBalance: balance, models: [], dailyUsage: [])
        let display = DashboardQuotaPresentation(snapshot: snapshot, quotaScope: .all, antigravityPlan: .free,
                                                 glmEnabled: true, deepSeekEnabled: true)
        let cards = display.cards
        XCTAssertEqual(cards.count, 5)
        XCTAssertEqual(Set(cards.map(\.id)).count, cards.count)
        XCTAssertEqual(cards.prefix(2).flatMap(\.windows), ["agy-5h", "DeepSeek"])
        let missing = cards.suffix(3).compactMap { card -> String? in
            guard case .group(let group) = card, group.quotas.isEmpty else { return nil }
            return group.unavailableText
        }
        XCTAssertEqual(missing, ["暂无额度数据", "7d 暂无额度数据", "GLM 额度暂无数据"])
    }

    func testDashboardQuotaGroupsOmitMissingFiveHourAndRetainMissingWeekly() {
        let fiveHour = QuotaSnapshot(id: "agy-5h", title: "5 小时", remaining: 0.5, resetText: "稍后",
                                     provider: .antigravity, window: .fiveHour)
        let groups = DashboardQuotaGroup.groups(channel: .antigravity, quotas: [fiveHour], scope: .all)
        XCTAssertEqual(groups[0].unavailableText, "7d 暂无额度数据")
        XCTAssertEqual(groups[0].itemCount, 2)

        XCTAssertTrue(DashboardQuotaGroup.groups(channel: .antigravity, quotas: [], scope: .none).isEmpty)
        let missingWeekly = DashboardQuotaGroup.groups(channel: .antigravity, quotas: [], scope: .all)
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

private struct DashboardQuotaCardsProbe: View {
    let snapshot: DashboardSnapshot
    let report: ([String]) -> Void
    var settings = DashboardQuotaSettings()

    var body: some View {
        let rows = settings.presentation(for: snapshot).cards.flatMap { card in
            card.windows.isEmpty ? ["missing"] : card.windows
        }
        Color.clear.frame(width: 1, height: 1)
            .onChange(of: rows, initial: true) { _, rows in report(rows) }
    }
}

private struct QuotaScopeProbe: View {
    var preferences: QuotaDisplayPreferences
    let report: (QuotaDisplayScope) -> Void

    var body: some View {
        Color.clear.frame(width: 1, height: 1)
            .onChange(of: preferences.wrappedValue, initial: true) { _, scope in report(scope) }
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

private extension DashboardQuotaCard {
    var windows: [String] {
        switch self {
        case .group(let group): group.quotas.map(\.id)
        case .balance: ["DeepSeek"]
        }
    }
}

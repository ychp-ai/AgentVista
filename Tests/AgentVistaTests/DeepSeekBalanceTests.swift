import Foundation
import XCTest
@testable import AgentVista

final class DeepSeekBalanceTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let example = """
        {"is_available":true,"balance_infos":[
            {"currency":"CNY","total_balance":"110.00","granted_balance":"10.00","topped_up_balance":"100.00"},
            {"currency":"USD","total_balance":"0.001200"}
        ]}
        """

    func testKeepsTotalBalancePerCurrencyAndDoesNotInventAmounts() throws {
        let balance = try XCTUnwrap(DeepSeekBalance.parse(Data(example.utf8), at: now))
        XCTAssertEqual(balance.formatted, "¥110.00 · $0.0012")
        XCTAssertTrue(balance.isAvailable)
        XCTAssertTrue(balance.isCurrent(at: now.addingTimeInterval(299)))
        XCTAssertFalse(balance.isCurrent(at: balance.expiresAt))
        let zero = #"{"is_available":false,"balance_infos":[{"currency":"USD","total_balance":"0"}]}"#
        let unavailable = try XCTUnwrap(DeepSeekBalance.parse(Data(zero.utf8), at: now))
        XCTAssertEqual(unavailable.formatted, "$0.00")
        XCTAssertFalse(unavailable.isAvailable)
        for bad in ["", "nan", "1.2junk", ".5", "12.34.56", "0e4", "24%"] {
            let json = zero.replacingOccurrences(of: #""0""#, with: "\"\(bad)\"")
            XCTAssertNil(DeepSeekBalance.parse(Data(json.utf8), at: now))
        }
        XCTAssertNil(DeepSeekBalance.parse(Data(zero.replacingOccurrences(of: "USD", with: "EUR").utf8), at: now))
        XCTAssertNil(DeepSeekBalance.parse(Data(#"{"is_available":true,"balance_infos":[]}"#.utf8), at: now))
    }

    @MainActor
    func testAmountHasNoPercentProgressCountdownOrUsedLabel() throws {
        let balance = try XCTUnwrap(DeepSeekBalance.parse(Data(example.utf8), at: now))
        let snapshot = DashboardSnapshot(planName: "Free", updatedText: "", periods: [], quotas: [],
            deepSeekBalance: balance, models: [], dailyUsage: [], channel: .codex)
        let only = QuotaDisplayScope([.deepSeekBalance])
        let expired = DashboardQuotaPresentation(snapshot: snapshot.displayed(at: balance.expiresAt),
            quotaScope: only, antigravityPlan: .unspecified, deepSeekEnabled: true)
        XCTAssertEqual(expired.unavailableText, "暂无 DeepSeek 余额数据")
        XCTAssertFalse(expired.showsIdentity)
        XCTAssertNil(DashboardQuotaPresentation(snapshot: snapshot, quotaScope: .none, antigravityPlan: .unspecified).balance)
        XCTAssertEqual(DashboardQuotaPresentation(snapshot: snapshot, quotaScope: only, antigravityPlan: .unspecified).balance, balance)
        for mode in [QuotaDisplayPreference.used, .remaining] {
            let config = MenuBarLabelConfiguration(showsLivePreview: true, quotaDisplay: mode,
                                                   quotaScope: only, showsResetCountdown: true)
            let status = StatusItemPresentation(snapshot: snapshot, configuration: config, now: now)
            let metric = try XCTUnwrap(status.metrics.first)
            XCTAssertEqual(status.label, "DeepSeek ¥110.00 · $0.0012")
            XCTAssertEqual(snapshot.menuBarLabel(configuration: config), status.label)
            XCTAssertNil(metric.fraction)
            XCTAssertNil(metric.resetText)
            XCTAssertGreaterThan(metric.valueWidth, StatusItemLayoutMetrics.richValueWidth)
            XCTAssertFalse(status.tooltip.contains("已用"))
            XCTAssertEqual(NotchSummaryLayout.label(for: status, quotaDisplay: mode), "可用余额")
            XCTAssertTrue(StatusItemPresentation(snapshot: snapshot, configuration: config, now: balance.expiresAt).metrics.isEmpty)
            let hidden = MenuBarLabelConfiguration(showsLivePreview: true, quotaDisplay: mode,
                                                   quotaScope: .none, showsResetCountdown: true)
            XCTAssertTrue(StatusItemPresentation(snapshot: snapshot, configuration: hidden, now: now).metrics.isEmpty)
        }
    }

    func testKeyStorageAndRequestsAreIsolatedByAccountService() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let deep = AccountService.deepSeek.store(home: home)
        let glm = AccountService.glm.store(home: home)
        let china = AccountCredential(region: .china, key: "glm.test_key")
        let global = AccountCredential(region: .global, key: "glm.test_key")
        let balance = AccountCredential(region: nil, key: "sk-test")
        XCTAssertNotEqual(china.fingerprint, global.fingerprint)
        XCTAssertThrowsError(try glm.save(balance))
        XCTAssertThrowsError(try deep.save(china))
        try glm.save(china)
        try deep.save(balance)
        XCTAssertEqual(deep.load(), balance)
        XCTAssertEqual(glm.load(), china)
        let attributes = try FileManager.default.attributesOfItem(atPath: glm.url.path)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o600)
        try glm.save(nil)
        XCTAssertNil(glm.load())
        XCTAssertEqual(deep.load(), balance)
        for (credential, endpoint) in [
            (china, "https://open.bigmodel.cn/api/monitor/usage/quota/limit"),
            (global, "https://api.z.ai/api/monitor/usage/quota/limit"),
            (balance, "https://api.deepseek.com/user/balance")
        ] {
            let request = try XCTUnwrap(AccountAPI.request(for: credential))
            XCTAssertEqual(request.url?.absoluteString, endpoint)
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer \(credential.key)")
            XCTAssertNil(request.httpBody)
            XCTAssertEqual(request.timeoutInterval, 15)
        }
        for key in ["", "x\ny", "x-- x", String(repeating: "k", count: 513)] {
            XCTAssertNil(AccountAPI.request(for: .init(region: nil, key: key)))
        }
    }

    func testBalanceOnlyAccountSurvivesUsageFiltersAndNeverAddsQuotaHistory() async throws {
        let date = now
        let balance = try XCTUnwrap(DeepSeekBalance.parse(Data(example.utf8), at: now))
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let source = AccountObservationSource<DeepSeekBalance>(
            now: { date }, enabled: { true }, credential: { .init(region: nil, key: "demo") },
            fetch: { _, _ in balance }, current: { value, _ in value }
        )
        let client = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("empty-codex"),
            databaseURL: home.appendingPathComponent("store/usage.sqlite"), now: { date }, deepSeek: source
        )
        _ = try await client.updateQuotaObservations()
        for channel in [UsageChannel.all, .codex, .antigravity] {
            guard case .loaded(let snapshot, _) = try await client.loadCached(channel: channel) else {
                return XCTFail("Missing balance")
            }
            XCTAssertEqual(snapshot.deepSeekBalance, balance)
            XCTAssertTrue(snapshot.quotas.isEmpty)
            XCTAssertTrue(snapshot.quotaHistory.points.isEmpty)
            XCTAssertEqual(snapshot.totalTokens, 0)
        }
    }

    func testMigrationPreservesExplicitGLMChoicesAndLeavesDeepSeekOptIn() throws {
        let suite = "AccountMigration-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: "pi.collectionEnabled")
        defaults.set(false, forKey: "menuBar.quotas.piMonthly")
        defaults.set(true, forKey: "dashboard.quotas.piFiveHour")
        defaults.set(false, forKey: "dashboard.quotas.glmFiveHour")
        AppIdentityMigration.migrateQuotaScopeDefaults(defaults: defaults)
        XCTAssertTrue(defaults.bool(forKey: AppPreferenceKeys.glmCollectionEnabled))
        XCTAssertFalse(QuotaDisplayScope.load(.menuBar, from: defaults)[.glmMonthly])
        XCTAssertFalse(QuotaDisplayScope.load(.dashboard, from: defaults)[.glmFiveHour])
        XCTAssertNil(defaults.object(forKey: AppPreferenceKeys.deepSeekCollectionEnabled))
        defaults.set(false, forKey: AppPreferenceKeys.glmCollectionEnabled)
        AppIdentityMigration.migrateQuotaScopeDefaults(defaults: defaults)
        XCTAssertFalse(defaults.bool(forKey: AppPreferenceKeys.glmCollectionEnabled))
    }
}

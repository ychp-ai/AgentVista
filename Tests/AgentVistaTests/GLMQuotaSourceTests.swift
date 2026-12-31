import Foundation
import XCTest
@testable import AgentVista

/// A tiny lock box so @Sendable closures can share mutable test state under Swift 6.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) { storage = value }

    var value: Value {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); defer { lock.unlock() }; storage = newValue }
    }
}

final class GLMQuotaSourceTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_700_000_000)
    private func quota(id: String, remaining: Double, resetsIn: TimeInterval, now: Date) -> QuotaSnapshot {
        QuotaSnapshot(
            id: id, title: "5 小时", remaining: remaining, resetText: "",
            resetsAt: now.addingTimeInterval(resetsIn), observedAt: now, provider: .glm, window: .fiveHour
        )
    }

    func testQuotaRequestsAreThrottledAndFailuresRetainOnlyUnexpiredData() async throws {
        let tick = Locked(0.0)
        let date = start
        let enabled = Locked(false)
        let calls = Locked(0)
        let key = Locked<AccountCredential?>(nil)
        let value = quota(id: "glm-5h", remaining: 0.75, resetsIn: 90, now: date)
        let source = AccountObservationSource<QuotaSnapshot>(
            now: { date.addingTimeInterval(tick.value) }, enabled: { enabled.value },
            credential: { key.value }, fetch: { _, _ in
                calls.value += 1
                return calls.value == 1 ? value : nil
            }, current: { $0.isCurrent(at: $1) ? $0 : nil }, uptime: { tick.value }
        )
        _ = try await source.refresh()
        enabled.value = true
        _ = try await source.refresh()
        XCTAssertEqual(calls.value, 0)
        key.value = .init(region: .china, key: "test")
        let first = try await source.refresh()
        XCTAssertTrue(first)
        tick.value = 59
        _ = try await source.refresh()
        XCTAssertEqual(calls.value, 1)
        tick.value = 60
        _ = try await source.refresh()
        XCTAssertEqual(calls.value, 2)
        let retained = await source.value(at: date.addingTimeInterval(61))
        XCTAssertEqual(retained, value)
        tick.value = 91
        let expired = try await source.refresh()
        XCTAssertTrue(expired)
        let missing = await source.value(at: date.addingTimeInterval(91))
        XCTAssertNil(missing)
        XCTAssertEqual(calls.value, 2)
    }

    func testChangingRegionInvalidatesObservationAndRechecksImmediately() async throws {
        let date = start
        let calls = Locked(0)
        let key = Locked<AccountCredential?>(.init(region: .china, key: "test"))
        let source = AccountObservationSource<Int>(
            now: { date }, enabled: { true }, credential: { key.value },
            fetch: { _, _ in calls.value += 1; return calls.value == 1 ? 17 : nil },
            current: { value, _ in value }
        )
        _ = try await source.refresh()
        key.value = .init(region: .global, key: "test")
        let hidden = await source.value(at: date)
        XCTAssertNil(hidden)
        let changed = try await source.refresh()
        XCTAssertTrue(changed)
        XCTAssertEqual(calls.value, 2)
        let missing = await source.value(at: date)
        XCTAssertNil(missing)
    }

    func testDisablingQueryDuringFetchDiscardsObservation() async throws {
        let date = start
        let enabled = Locked(true)
        let source = AccountObservationSource<Int>(
            now: { date }, enabled: { enabled.value }, credential: { .init(region: .china, key: "test") },
            fetch: { _, _ in enabled.value = false; return 1 },
            current: { value, _ in value }
        )
        let changed = try await source.refresh()
        XCTAssertFalse(changed)
        enabled.value = true
        let missing = await source.value(at: date)
        XCTAssertNil(missing)
    }

    func testClientExposesGLMQuotaThroughTheSharedRefreshAndChannelFilter() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("glm-client-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home.appendingPathComponent("empty-codex"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let preferences = Locked(true)
        let fetchCount = Locked(0)
        let start = self.start
        let observation = [
            QuotaSnapshot(id: "glm-china-5h", title: "5 小时", remaining: 0.8, resetText: "",
                          resetsAt: start.addingTimeInterval(3_600), observedAt: start, provider: .glm, window: .fiveHour),
            QuotaSnapshot(id: "glm-china-monthly", title: "月", remaining: 0.4, resetText: "",
                          resetsAt: start.addingTimeInterval(20 * 86_400), observedAt: start, provider: .glm, window: .monthly)
        ]
        let client = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("empty-codex"),
            databaseURL: home.appendingPathComponent("store/usage.sqlite"),
            now: { start },
            glm: .init(now: { start }, enabled: { preferences.value },
                       credential: { .init(region: .china, key: "test") }, fetch: { _, _ in
                fetchCount.value += 1
                return observation
            }, current: { values, _ in values })
        )

        let first = try await client.updateQuotaObservations()
        XCTAssertTrue(first)
        XCTAssertEqual(fetchCount.value, 1)
        let aggregate = try await client.loadCached()
        guard case let .loaded(snapshot, summary) = aggregate else { return XCTFail("Expected GLM quota without any usage") }
        XCTAssertEqual(snapshot.quotas.map(\.id), ["glm-china-5h", "glm-china-monthly"])
        XCTAssertEqual(summary.antigravity, .missing)

        let codexOnly = try await client.loadCached(channel: .codex)
        guard case let .loaded(codexSnapshot, _) = codexOnly else { return XCTFail("Expected the Codex channel") }
        XCTAssertEqual(codexSnapshot.quotas, observation, "GLM is independent of usage filters")

        let unchanged = try await client.updateQuotaObservations()
        XCTAssertFalse(unchanged)
        XCTAssertEqual(fetchCount.value, 1)
        preferences.value = false
        let changed = try await client.updateQuotaObservations()
        XCTAssertTrue(changed)
        XCTAssertEqual(fetchCount.value, 1)
        let off = try await client.loadCached()
        guard case .empty = off else { return XCTFail("Expected no data once GLM is off") }
    }

    func testProviderIdentityAndCapabilityDeclaration() {
        XCTAssertEqual(UsageProvider.allCases, [.codex, .antigravity, .glm, .deepSeek])
        XCTAssertNil(UsageProvider(rawValue: "pi"))
        for provider in [UsageProvider.glm, .deepSeek] {
            XCTAssertEqual(UsageProvider(threadID: provider.threadID(for: "abc")), provider)
            XCTAssertEqual(provider.meters.quotaStorage, .inMemoryAccountLevel)
            XCTAssertFalse(provider.meters.supportsTokenAttribution)
            XCTAssertEqual(provider.meters.planSource, .providerIdentifier)
        }
        XCTAssertEqual(UsageProvider.codex.meters.quotaStorage, .persistedThreadBound)
        XCTAssertTrue(UsageProvider.codex.meters.supportsTokenAttribution)
        XCTAssertEqual(UsageProvider.antigravity.meters.planSource, .cliInference)
    }

    func testIndependentPollingDoesNotRequestOtherAccountOrCLISources() async throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let now = start
        let glmCount = Locked(0)
        let observation = quota(id: "glm-5h", remaining: 0.8, resetsIn: 600, now: now)
        let glm = AccountObservationSource<[QuotaSnapshot]>(
            now: { now }, enabled: { true }, credential: { .init(region: .china, key: "test") }, fetch: { _, _ in
                glmCount.value += 1
                return [observation]
            }, current: { values, _ in values }
        )
        let deepSeekCount = Locked(0)
        let cliCount = Locked(0)
        let deepSeek = AccountObservationSource<DeepSeekBalance>(
            now: { now }, enabled: { true }, credential: { .init(region: nil, key: "test") }, fetch: { _, _ in
                deepSeekCount.value += 1
                return DeepSeekBalance(amounts: [.init(currency: "CNY", total: "3.50")], isAvailable: true, observedAt: now)
            }, current: { value, _ in value }
        )
        let client = try LiveDashboardDataClient(
            codexRootURL: home.appendingPathComponent("codex"),
            databaseURL: home.appendingPathComponent("store/usage.sqlite"), now: { now },
            antigravityPreferences: { .init(isCollectionEnabled: true) },
            antigravityQuotaFetcher: { _, _ in cliCount.value += 1; return nil },
            glm: glm, deepSeek: deepSeek
        )
        _ = try await client.updateQuotaObservations(in: .init(quotaServices: [.deepSeek]))
        XCTAssertEqual(deepSeekCount.value, 1)
        XCTAssertEqual(glmCount.value, 0)
        XCTAssertEqual(cliCount.value, 0)
        _ = try await client.updateQuotaObservations(in: .init(quotaServices: [.glm]))
        XCTAssertEqual(glmCount.value, 1)
        XCTAssertEqual(cliCount.value, 0)
        guard case .loaded(let snapshot, _) = try await client.loadCached() else {
            return XCTFail("Previous balance and current GLM quota should both be readable")
        }
        XCTAssertNotNil(snapshot.deepSeekBalance)
        XCTAssertEqual(snapshot.quotas.map(\.provider), [.glm])
        _ = try await client.updateQuotaObservations(in: .init(quotaServices: [.antigravity]))
        XCTAssertEqual(cliCount.value, 1)
    }

    func testQuotaGroupsMentionGLMOnlyWhenItIsEnabledOrShowingQuotas() {
        let start = self.start
        let glm = QuotaSnapshot(id: "glm-china-5h", title: "5 小时", remaining: 0.8, resetText: "",
                                observedAt: start, provider: .glm, window: .fiveHour)
        XCTAssertEqual(DashboardQuotaGroup.groups(channel: .all, quotas: [], scope: .all).map(\.provider), [.codex, .antigravity])
        let idle = DashboardQuotaGroup.groups(channel: .all, quotas: [], scope: .all, glmEnabled: false)
        XCTAssertFalse(idle.contains { $0.provider == .glm })
        let enabled = DashboardQuotaGroup.groups(channel: .all, quotas: [], scope: .all, glmEnabled: true)
        XCTAssertEqual(enabled.first { $0.provider == .glm }?.unavailableText, "GLM 额度暂无数据")
        let shown = DashboardQuotaGroup.groups(channel: .deepSeek, quotas: [glm], scope: .none, glmEnabled: false)
        XCTAssertEqual(shown.map(\.provider), [.glm])
        XCTAssertNil(shown.first?.unavailableText)

        let snapshot = DashboardSnapshot(
            planName: "Free", updatedText: "", periods: [], quotas: [glm], models: [], dailyUsage: [], channel: .deepSeek
        )
        let presentation = DashboardQuotaPresentation(
            snapshot: snapshot, quotaScope: .all, antigravityPlan: .unspecified, glmEnabled: true
        )
        XCTAssertEqual(presentation.cards.map(\.id), ["glm"])
        XCTAssertEqual(presentation.identity(at: start), "GLM Coding Plan")
        XCTAssertEqual(presentation.title(for: .glm, at: start), "GLM Coding Plan")
    }

    func testIdentityKeepsCodexAndAntigravityBehaviour() {
        let start = self.start
        let codex7d = QuotaSnapshot(id: "7d", title: "7 天", remaining: 0.8, resetText: "")
        let agy5h = QuotaSnapshot(id: "agy-gemini-5h", title: "5 小时", remaining: 0.6, resetText: "",
                                  provider: .antigravity, window: .fiveHour, group: "Gemini")
        func identity(_ quotas: [QuotaSnapshot], channel: UsageChannel) -> String {
            let snapshot = DashboardSnapshot(
                planName: "Plus", updatedText: "", periods: [], quotas: quotas, models: [], dailyUsage: [], channel: channel
            )
            return DashboardQuotaPresentation(
                snapshot: snapshot, quotaScope: .all, antigravityPlan: .unspecified
            ).identity(at: start)
        }
        XCTAssertTrue(identity([codex7d], channel: .codex).hasPrefix("Codex · Plus"))
        XCTAssertTrue(identity([agy5h], channel: .antigravity).hasPrefix("Antigravity"))
        XCTAssertTrue(identity([codex7d, agy5h], channel: .all).hasPrefix("Codex · Plus / AGY"))
        XCTAssertTrue(identity([codex7d], channel: .all).hasPrefix("Codex · Plus"))
        XCTAssertTrue(identity([], channel: .all).hasPrefix("Antigravity"), "Without Codex quota the first other provider in the channel is named")
        XCTAssertFalse(identity([], channel: .deepSeek).contains("DeepSeek"))
    }
}

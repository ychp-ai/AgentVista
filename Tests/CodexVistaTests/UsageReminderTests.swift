import Foundation
import XCTest
@testable import CodexVista

final class UsageReminderEvaluatorTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_000_000)
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    func testConfigurationDefaultsToDisabledWithWeeklyQuotaAndEveryThresholdSelected() {
        let defaults = makeDefaults()
        let configuration = UsageReminderConfiguration.load(from: defaults)

        XCTAssertFalse(configuration.isEnabled)
        XCTAssertEqual(configuration.quotas, [.weekly])
        XCTAssertEqual(configuration.thresholds, Set(UsageReminderThreshold.allCases))
    }

    func testFirstObservationUsesMostUrgentReachedThresholdAndMarksHigherLevels() throws {
        let evaluation = evaluate(remaining: 0.10)

        XCTAssertEqual(evaluation.events.map(\.threshold), [.ten])
        let state = try XCTUnwrap(evaluation.deliveredCheckpoint.quotas["5h"])
        XCTAssertEqual(state.deliveredThresholds, [20, 10])

        let aboveBoundary = evaluate(remaining: 0.200_001)
        XCTAssertTrue(aboveBoundary.events.isEmpty)
        XCTAssertEqual(evaluate(remaining: 0.20).events.map(\.threshold), [.twenty])
    }

    func testProgressiveThresholdsFireOncePerCycle() throws {
        let first = evaluate(remaining: 0.19)
        XCTAssertEqual(first.events.map(\.threshold), [.twenty])

        let second = evaluate(
            remaining: 0.09,
            observedOffset: 60,
            checkpoint: first.deliveredCheckpoint
        )
        XCTAssertEqual(second.events.map(\.threshold), [.ten])

        let repeated = evaluate(
            remaining: 0.09,
            observedOffset: 120,
            checkpoint: second.deliveredCheckpoint
        )
        XCTAssertTrue(repeated.events.isEmpty)

        let third = evaluate(
            remaining: 0.04,
            observedOffset: 180,
            checkpoint: repeated.deliveredCheckpoint
        )
        XCTAssertEqual(third.events.map(\.threshold), [.five])
        XCTAssertEqual(
            try XCTUnwrap(third.deliveredCheckpoint.quotas["5h"]).deliveredThresholds,
            [20, 10, 5]
        )
    }

    func testJumpingAcrossAllLevelsSendsOnlyFivePercentReminder() throws {
        let evaluation = evaluate(remaining: 0.04)

        XCTAssertEqual(evaluation.events.map(\.threshold), [.five])
        XCTAssertEqual(
            try XCTUnwrap(evaluation.deliveredCheckpoint.quotas["5h"]).deliveredThresholds,
            [20, 10, 5]
        )
    }

    func testNewResetCycleRearmsButOlderObservationIsIgnored() {
        let first = evaluate(remaining: 0.19, kind: .weekly)
        let sameCycleRecovery = evaluate(
            remaining: 0.80,
            observedOffset: 60,
            checkpoint: first.deliveredCheckpoint,
            kind: .weekly
        )
        XCTAssertTrue(sameCycleRecovery.events.isEmpty)

        let newCycle = evaluate(
            remaining: 0.19,
            observedOffset: 120,
            resetOffset: 14_400,
            checkpoint: sameCycleRecovery.deliveredCheckpoint,
            kind: .weekly
        )
        XCTAssertEqual(newCycle.events.map(\.threshold), [.twenty])

        let older = evaluate(
            remaining: 0.04,
            observedOffset: 30,
            resetOffset: 18_000,
            checkpoint: newCycle.deliveredCheckpoint,
            kind: .weekly
        )
        XCTAssertTrue(older.events.isEmpty)
        XCTAssertEqual(older.baselineCheckpoint, newCycle.deliveredCheckpoint)
    }

    func testScopeSelectionAndCombinedNotificationAreDeterministic() throws {
        let configuration = UsageReminderConfiguration(
            isEnabled: true,
            quotas: [.fiveHour, .weekly],
            thresholds: [.twenty, .ten, .five]
        )
        let evaluation = UsageReminderEvaluator.evaluate(
            quotas: [
                quota(.weekly, remaining: 0.09),
                quota(.fiveHour, remaining: 0.19)
            ],
            configuration: configuration,
            checkpoint: .empty,
            now: now,
            calendar: calendar
        )
        let notification = try XCTUnwrap(UsageReminderNotification(events: evaluation.events))

        XCTAssertEqual(evaluation.events.map(\.quota), [.fiveHour, .weekly])
        XCTAssertEqual(notification.title, "额度提醒")
        XCTAssertEqual(
            notification.body,
            "Antigravity 5H 剩余 19%，1月12日 14:46 重置。\n7d 剩余 9%，1月12日 14:46 重置。"
        )
        XCTAssertFalse(notification.body.contains("后重置"))
        XCTAssertTrue(notification.identifier.hasPrefix(UsageReminderNotification.identifierPrefix))
    }

    func testCheckpointCodecIsVersionedAndContainsNoConversationData() throws {
        let checkpoint = evaluate(remaining: 0.19).deliveredCheckpoint
        let data = try XCTUnwrap(UsageReminderCheckpointCodec.encode(checkpoint))
        let encoded = String(decoding: data, as: UTF8.self)

        XCTAssertEqual(UsageReminderCheckpointCodec.decode(data), checkpoint)
        XCTAssertFalse(encoded.contains("private prompt text"))
        XCTAssertFalse(encoded.contains("sourceFile"))
        XCTAssertEqual(
            UsageReminderCheckpointCodec.decode(Data("{}".utf8)),
            .empty
        )
    }

    func testSlidingResetMovementDoesNotRepeatButLowerThresholdStillFires() {
        let first = evaluate(remaining: 0.19)
        let shifted = evaluate(remaining: 0.19, observedOffset: 60, resetOffset: 3_900,
                               checkpoint: first.deliveredCheckpoint)
        XCTAssertTrue(shifted.events.isEmpty)
        let lower = evaluate(remaining: 0.09, observedOffset: 120, resetOffset: 4_100,
                             checkpoint: shifted.deliveredCheckpoint)
        XCTAssertEqual(lower.events.map(\.threshold), [.ten])
    }

    func testSlidingReminderRearmsAfterRecoveryButRespectsThresholdCooldown() {
        let first = evaluate(remaining: 0.19)
        let recovered = evaluate(remaining: 0.22, observedOffset: 300, checkpoint: first.deliveredCheckpoint)
        let tooSoon = evaluate(remaining: 0.19, observedOffset: 600, checkpoint: recovered.deliveredCheckpoint)
        XCTAssertTrue(tooSoon.events.isEmpty)
        let later = evaluate(remaining: 0.19, observedOffset: 3_601, checkpoint: tooSoon.deliveredCheckpoint)
        XCTAssertEqual(later.events.map(\.threshold), [.twenty])
    }

    func testEmptySlidingWindowRearmsAfterFullRecovery() {
        let first = evaluate(remaining: 0.19)
        let emptyWindow = QuotaSnapshot(
            id: "5h", title: "Antigravity", remaining: 1, resetText: "—",
            resetsAt: nil, observedAt: now.addingTimeInterval(3_600),
            provider: .antigravity
        )
        let recovered = UsageReminderEvaluator.evaluate(
            quotas: [emptyWindow],
            configuration: UsageReminderConfiguration(isEnabled: true, quotas: [.fiveHour],
                                                       thresholds: [.twenty, .ten, .five]),
            checkpoint: first.deliveredCheckpoint, now: now.addingTimeInterval(3_600), calendar: calendar
        )
        XCTAssertTrue(recovered.events.isEmpty)
        XCTAssertTrue(recovered.deliveredCheckpoint.quotas["5h"]?.deliveredThresholds.isEmpty == true)
        let later = evaluate(remaining: 0.19, observedOffset: 3_601, resetOffset: 7_200,
                             checkpoint: recovered.deliveredCheckpoint)
        XCTAssertEqual(later.events.map(\.threshold), [.twenty])
    }

    func testOnlyAvailableOfficialQuotaReminderCanBeConfigured() {
        let defaults = makeDefaults()
        defaults.set(false, forKey: AppPreferenceKeys.weeklyReminderEnabled)
        XCTAssertTrue(UsageReminderConfiguration.load(from: defaults).quotas.isEmpty)
        defaults.set(true, forKey: AppPreferenceKeys.weeklyReminderEnabled)
        XCTAssertEqual(UsageReminderConfiguration.load(from: defaults).quotas, [.weekly])
    }

    func testOldCheckpointWithoutSlidingCooldownStillDecodes() {
        let json = #"{"version":1,"quotas":{"7d":{"resetsAtMilliseconds":100,"deliveredThresholds":[20],"lastObservedAtMilliseconds":50,"lastRemaining":0.19}}}"#
        let checkpoint = UsageReminderCheckpointCodec.decode(Data(json.utf8))
        XCTAssertEqual(checkpoint.quotas["7d"]?.deliveredThresholds, [20])
        XCTAssertNil(checkpoint.quotas["7d"]?.lastDeliveredAtByThreshold)
    }

    private func evaluate(
        remaining: Double,
        observedOffset: TimeInterval = 0,
        resetOffset: TimeInterval = 3_600,
        checkpoint: UsageReminderCheckpoint = .empty,
        kind: UsageReminderQuota = .fiveHour
    ) -> UsageReminderEvaluation {
        UsageReminderEvaluator.evaluate(
            quotas: [quota(
                kind,
                remaining: remaining,
                observedOffset: observedOffset,
                resetOffset: resetOffset
            )],
            configuration: UsageReminderConfiguration(
                isEnabled: true,
                quotas: [kind],
                thresholds: [.twenty, .ten, .five]
            ),
            checkpoint: checkpoint,
            now: now,
            calendar: calendar
        )
    }

    private func quota(
        _ kind: UsageReminderQuota,
        remaining: Double,
        observedOffset: TimeInterval = 0,
        resetOffset: TimeInterval = 3_600
    ) -> QuotaSnapshot {
        QuotaSnapshot(
            id: kind.rawValue,
            title: kind.title,
            remaining: remaining,
            resetText: "",
            resetsAt: now.addingTimeInterval(resetOffset),
            observedAt: now.addingTimeInterval(observedOffset)
        )
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "UsageReminderEvaluatorTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }
}

@MainActor
final class UsageReminderControllerTests: XCTestCase {
    func testDeniedPermissionKeepsThresholdPendingAndAuthorizationLaterDelivers() async {
        let now = Date()
        let snapshot = reminderSnapshot(now: now, remaining: 0.09)
        let store = DashboardStore(
            client: ReminderDashboardClient(result: .loaded(snapshot, .reminderFixture))
        )
        await store.loadCached()
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKeys.usageRemindersEnabled)
        let client = FakeUsageNotificationClient(status: .denied)
        let controller = UsageReminderController(
            store: store,
            defaults: defaults,
            notificationClient: client
        )

        controller.start()
        await eventually {
                controller.authorizationStatus == .denied
                && UsageReminderCheckpointCodec.decode(
                    defaults.data(forKey: AppPreferenceKeys.usageReminderCheckpoint)
                ).quotas["7d"] != nil
        }
        XCTAssertTrue(client.deliveries.isEmpty)
        XCTAssertEqual(controller.authorizationStatus, .denied)
        let deniedCheckpoint = UsageReminderCheckpointCodec.decode(
            defaults.data(forKey: AppPreferenceKeys.usageReminderCheckpoint)
        )
        XCTAssertTrue(deniedCheckpoint.quotas["7d"]?.deliveredThresholds.isEmpty == true)

        client.status = .authorized
        controller.applicationDidBecomeActive()
        await eventually { client.deliveries.count == 1 }
        XCTAssertEqual(client.deliveries.first?.title, "Codex 额度提醒")
        let deliveredCheckpoint = UsageReminderCheckpointCodec.decode(
            defaults.data(forKey: AppPreferenceKeys.usageReminderCheckpoint)
        )
        XCTAssertEqual(deliveredCheckpoint.quotas["7d"]?.deliveredThresholds, [20, 10])
    }

    func testDeliveryFailureDoesNotConsumeThreshold() async {
        let now = Date()
        let snapshot = reminderSnapshot(now: now, remaining: 0.19)
        let store = DashboardStore(
            client: ReminderDashboardClient(result: .loaded(snapshot, .reminderFixture))
        )
        await store.loadCached()
        let defaults = makeDefaults()
        defaults.set(true, forKey: AppPreferenceKeys.usageRemindersEnabled)
        let client = FakeUsageNotificationClient(status: .authorized, shouldFail: true)
        let controller = UsageReminderController(
            store: store,
            defaults: defaults,
            notificationClient: client
        )

        controller.start()
        await eventually { client.deliveryAttempts == 1 }
        let checkpoint = UsageReminderCheckpointCodec.decode(
            defaults.data(forKey: AppPreferenceKeys.usageReminderCheckpoint)
        )
        XCTAssertTrue(checkpoint.quotas["7d"]?.deliveredThresholds.isEmpty == true)
    }

    private func reminderSnapshot(now: Date, remaining: Double) -> DashboardSnapshot {
        DashboardSnapshot(
            planName: "Plus",
            updatedText: "刚刚",
            periods: [
                PeriodUsage(
                    id: "allTime", title: "累计", total: 1,
                    uncachedInput: 1, cachedInput: 0, output: 0, reasoning: 0
                )
            ],
            quotas: [
                QuotaSnapshot(
                    id: "7d", title: "7 天", remaining: remaining, resetText: "",
                    resetsAt: now.addingTimeInterval(3_600), observedAt: now
                )
            ],
            models: [],
            dailyUsage: []
        )
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "UsageReminderControllerTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private func eventually(
        timeout: TimeInterval = 1,
        condition: @escaping @MainActor () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Condition was not met before timeout")
    }
}

@MainActor
private final class FakeUsageNotificationClient: UsageNotificationClient {
    var status: UsageReminderAuthorizationStatus
    var shouldFail: Bool
    private(set) var deliveries: [UsageReminderNotification] = []
    private(set) var deliveryAttempts = 0

    init(status: UsageReminderAuthorizationStatus, shouldFail: Bool = false) {
        self.status = status
        self.shouldFail = shouldFail
    }

    func authorizationStatus() async -> UsageReminderAuthorizationStatus { status }

    func requestAuthorization() async throws -> Bool {
        status = .authorized
        return true
    }

    func deliver(_ notification: UsageReminderNotification) async throws {
        deliveryAttempts += 1
        if shouldFail { throw ReminderTestError.deliveryFailed }
        deliveries.append(notification)
    }
}

private actor ReminderDashboardClient: DashboardDataClient {
    let result: DashboardDataResult

    init(result: DashboardDataResult) {
        self.result = result
    }

    func loadCached() async throws -> DashboardDataResult { result }
    func refreshUsage() async throws -> DashboardDataResult { result }
    func backfillHistory() async throws -> DashboardDataResult { result }
    func rebuildFromLocalData(
        progress: @escaping CodexImportProgressHandler
    ) async throws -> DashboardDataResult { result }
}

private enum ReminderTestError: Error {
    case deliveryFailed
}

private extension SourceSummary {
    static let reminderFixture = SourceSummary(
        cli: .connected,
        desktop: .connected,
        index: .connected,
        lastSuccessfulRefresh: Date()
    )
}

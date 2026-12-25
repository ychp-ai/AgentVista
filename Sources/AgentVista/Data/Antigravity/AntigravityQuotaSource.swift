import Foundation

/// CLI observation runs outside the database queue. A successful empty response
/// suppresses the Orca fallback, which may describe a different account.
actor AntigravityQuotaSource {
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let antigravityPreferences: @Sendable () -> AntigravityPreferences
    private let orcaQuotaURL: URL?
    private let antigravityQuotaFetcher: (@Sendable (Date, Calendar) async -> AntigravityCLIQuotaObservation?)?
    private let antigravityModelFetcher: (@Sendable (Date) async -> AntigravityCLIModelObservation?)?
    private var cliQuotaObservation: AntigravityCLIQuotaObservation?
    private var cliModelObservation: AntigravityCLIModelObservation?
    private var lastAggregate: (quotas: [QuotaSnapshot], planInference: AntigravityPlanInference?)?
    private var lastQuotaAttemptUptime: TimeInterval?
    private var lastModelAttemptUptime: TimeInterval?

    init(roots: AntigravitySourceRoots?, calendar: Calendar, now: @escaping @Sendable () -> Date,
         preferences: @escaping @Sendable () -> AntigravityPreferences,
         quotaFetcher: (@Sendable (Date, Calendar) async -> AntigravityCLIQuotaObservation?)?,
         modelFetcher: (@Sendable (Date) async -> AntigravityCLIModelObservation?)?) {
        self.calendar = calendar
        self.now = now
        antigravityPreferences = preferences
        antigravityQuotaFetcher = quotaFetcher
        antigravityModelFetcher = modelFetcher
        orcaQuotaURL = roots?.orca.deletingLastPathComponent()
            .appendingPathComponent("orca-usage-readings.json")
    }

    func refresh() async throws -> Bool {
        guard antigravityPreferences().isCollectionEnabled, let antigravityQuotaFetcher else {
            reset()
            return false
        }
        let uptime = ProcessInfo.processInfo.systemUptime
        if let previous = lastQuotaAttemptUptime, uptime - previous < 60 { return false }
        lastQuotaAttemptUptime = uptime
        let observedAt = now()
        let modelTask: Task<AntigravityCLIModelObservation?, Never>?
        if let antigravityModelFetcher,
           lastModelAttemptUptime.map({ uptime - $0 >= 10 * 60 }) ?? true {
            lastModelAttemptUptime = uptime
            modelTask = Task { await antigravityModelFetcher(observedAt) }
        } else {
            modelTask = nil
        }
        defer { modelTask?.cancel() }
        let result = await antigravityQuotaFetcher(observedAt, calendar)
        let models = await modelTask?.value
        try Task.checkCancellation()
        guard antigravityPreferences().isCollectionEnabled else {
            reset()
            return false
        }
        cliQuotaObservation = result
        if modelTask != nil { cliModelObservation = models }
        // Compare against the most recent aggregate, including one prepared
        // while the CLI was running. Expiry and Orca fallback can change the
        // effective result even when the CLI returned no observation.
        let current = effectiveSnapshot(at: now(), channel: .all)
        guard let lastAggregate else {
            return result != nil || !current.quotas.isEmpty
        }
        return lastAggregate.quotas != current.quotas || lastAggregate.planInference != current.planInference
    }

    private func reset() {
        lastAggregate = nil
        cliQuotaObservation = nil
        cliModelObservation = nil
        lastQuotaAttemptUptime = nil
        lastModelAttemptUptime = nil
    }

    func snapshot(at currentDate: Date, channel: UsageChannel) -> (
        quotas: [QuotaSnapshot], planInference: AntigravityPlanInference?
    ) {
        let result = effectiveSnapshot(at: currentDate, channel: channel)
        if channel == .all { lastAggregate = result }
        return result
    }

    private func effectiveSnapshot(at currentDate: Date, channel: UsageChannel) -> (
        quotas: [QuotaSnapshot], planInference: AntigravityPlanInference?
    ) {
        let preferences = antigravityPreferences()
        let agyQuotas: [QuotaSnapshot]
        if preferences.isCollectionEnabled && channel.includes(.antigravity) {
            agyQuotas = cliQuotaObservation.map { observation in
                observation.quotas.filter { $0.resetsAt.map { $0 > currentDate } ?? true }
            } ?? (orcaQuotaURL.map { OrcaQuotaReader.read(at: $0, now: currentDate, calendar: calendar) } ?? [])
        } else {
            agyQuotas = []
        }
        let inferredPlan: AntigravityPlanInference?
        if preferences.isCollectionEnabled,
           let inference = cliQuotaObservation?.planInference,
           inference.isCurrent(at: currentDate) {
            if inference.kind == .weeklyOnly, let models = cliModelObservation,
               models.isCurrent(at: currentDate), models.hasAdvancedGeminiModel {
                inferredPlan = AntigravityPlanInference(
                    kind: .advancedModel,
                    observedAt: max(inference.observedAt, models.observedAt),
                    expiresAt: min(inference.expiresAt, models.expiresAt)
                )
            } else {
                inferredPlan = inference
            }
        } else {
            inferredPlan = nil
        }
        return (agyQuotas, inferredPlan)
    }
}

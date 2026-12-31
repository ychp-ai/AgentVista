import Foundation

/// CLI observation runs outside the database queue. A successful empty response
/// suppresses the Orca fallback, which may describe a different account.
actor AntigravityQuotaSource {
    typealias Snapshot = (quotas: [QuotaSnapshot], planInference: AntigravityPlanInference?, cliHealth: SourceHealth)
    private let now: @Sendable () -> Date
    private let calendar: Calendar
    private let antigravityPreferences: @Sendable () -> AntigravityPreferences
    private let orcaQuotaURL: URL?
    private let cliInstalled: (@Sendable () -> Bool)?
    private let antigravityQuotaFetcher: (@Sendable (Date, Calendar) async -> AntigravityCLIQuotaObservation?)?
    private let antigravityModelFetcher: (@Sendable (Date) async -> AntigravityCLIModelObservation?)?
    private var cliQuotaObservation: AntigravityCLIQuotaObservation?
    private var cliModelObservation: AntigravityCLIModelObservation?
    private var lastAggregate: Snapshot?
    private var lastQueryFailed = false
    private var localFallback: [QuotaSnapshot]?
    private var lastQuotaAttemptUptime: TimeInterval?
    private var lastModelAttemptUptime: TimeInterval?


    init(roots: AntigravitySourceRoots?, calendar: Calendar, now: @escaping @Sendable () -> Date,
         preferences: @escaping @Sendable () -> AntigravityPreferences,
         cliInstalled: (@Sendable () -> Bool)? = nil,
         quotaFetcher: (@Sendable (Date, Calendar) async -> AntigravityCLIQuotaObservation?)?,
         modelFetcher: (@Sendable (Date) async -> AntigravityCLIModelObservation?)?) {
        self.calendar = calendar
        self.now = now
        antigravityPreferences = preferences
        self.cliInstalled = cliInstalled
        antigravityQuotaFetcher = quotaFetcher
        antigravityModelFetcher = modelFetcher
        orcaQuotaURL = roots?.orca.deletingLastPathComponent()
            .appendingPathComponent("orca-usage-readings.json")
    }

    func refresh() async throws -> Bool {
        guard antigravityPreferences().isQuotaEnabled, let antigravityQuotaFetcher else {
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
        guard antigravityPreferences().isQuotaEnabled else {
            reset()
            return false
        }
        cliQuotaObservation = result
        lastQueryFailed = result == nil
        localFallback = nil
        if modelTask != nil { cliModelObservation = models }
        // Compare against the most recent aggregate, including one prepared
        // while the CLI was running. Expiry and Orca fallback can change the
        // effective result even when the CLI returned no observation.
        let current = effectiveSnapshot(at: now(), channel: .all)
        guard let lastAggregate else {
            return result != nil || !current.quotas.isEmpty || current.cliHealth == .queryFailed
        }
        return lastAggregate.quotas != current.quotas || lastAggregate.planInference != current.planInference
            || lastAggregate.cliHealth != current.cliHealth
    }

    private func reset() {
        lastAggregate = nil
        lastQueryFailed = false
        localFallback = nil
        cliQuotaObservation = nil
        cliModelObservation = nil
        lastQuotaAttemptUptime = nil
        lastModelAttemptUptime = nil
    }

    func snapshot(at currentDate: Date, channel: UsageChannel, refreshLocal: Bool) -> Snapshot {
        if refreshLocal { localFallback = nil }
        let result = effectiveSnapshot(at: currentDate, channel: channel)
        if channel == .all { lastAggregate = result }
        return result
    }

    private var cliHealth: SourceHealth {
        // Installed agy may have no local sessions. Orca history is never evidence of CLI health.
        guard cliInstalled?() ?? (cliQuotaObservation != nil) else { return .missing }
        guard antigravityPreferences().isQuotaEnabled else { return .installed }
        if lastQueryFailed { return .queryFailed }
        return cliQuotaObservation != nil ? .connected : .installed
    }

    private func effectiveSnapshot(at currentDate: Date, channel: UsageChannel) -> Snapshot {
        let preferences = antigravityPreferences()
        let agyQuotas: [QuotaSnapshot]
        if preferences.isQuotaEnabled && channel.includes(.antigravity) {
            if cliQuotaObservation == nil, localFallback == nil, let orcaQuotaURL {
                localFallback = OrcaQuotaReader.read(at: orcaQuotaURL, now: currentDate, calendar: calendar)
            }
            agyQuotas = (cliQuotaObservation?.quotas ?? localFallback ?? []).filter { $0.isCurrent(at: currentDate) }
        } else {
            agyQuotas = []
        }
        let inferredPlan: AntigravityPlanInference?
        if preferences.isQuotaEnabled,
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
        return (agyQuotas, inferredPlan, cliHealth)
    }
}

extension AntigravityQuotaSource: QuotaObservingSource {}

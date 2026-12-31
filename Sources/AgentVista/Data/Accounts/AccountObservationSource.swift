import Foundation

/// Only quota and balance are requested. Usage events never enter this path.
/// Keep a failed account's last valid observation until its own expiry.
actor AccountObservationSource<Value: Equatable & Sendable>: QuotaObservingSource {
    private let now: @Sendable () -> Date
    private let enabled: @Sendable () -> Bool
    private let credential: @Sendable () -> AccountCredential?
    private let fetch: @Sendable (AccountCredential, Date) async -> Value?
    private let current: @Sendable (Value, Date) -> Value?
    private let uptime: @Sendable () -> TimeInterval
    private var observation: Value?
    private var fingerprint: String?
    private var lastAttempt: TimeInterval?
    private var generation: UInt64 = 0

    init(now: @escaping @Sendable () -> Date, enabled: @escaping @Sendable () -> Bool,
         credential: @escaping @Sendable () -> AccountCredential?,
         fetch: @escaping @Sendable (AccountCredential, Date) async -> Value?,
         current: @escaping @Sendable (Value, Date) -> Value?,
         uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.now = now
        self.enabled = enabled
        self.credential = credential
        self.fetch = fetch
        self.current = current
        self.uptime = uptime
    }

    func refresh() async throws -> Bool {
        try Task.checkCancellation()
        let previous = observation
        guard enabled(), let account = credential() else {
            reset()
            return previous != nil
        }
        if account.fingerprint != fingerprint {
            reset()
            fingerprint = account.fingerprint
        }

        let tick = uptime()
        if lastAttempt.map({ tick - $0 >= 60 }) ?? true {
            lastAttempt = tick
            generation &+= 1
            let request = generation
            let result = await fetch(account, now())
            try Task.checkCancellation()
            guard generation == request else { return false }
            guard enabled(), credential()?.fingerprint == fingerprint else {
                reset()
                return previous != nil
            }
            if let result { observation = result }
        }
        observation = observation.flatMap { current($0, now()) }
        return observation != previous
    }

    func value(at date: Date) -> Value? {
        guard enabled(), let observation, let fingerprint, credential()?.fingerprint == fingerprint else { return nil }
        return current(observation, date)
    }

    private func reset() {
        generation &+= 1
        lastAttempt = nil
        fingerprint = nil
        observation = nil
    }
}

extension AccountObservationSource where Value == [QuotaSnapshot] {
    static func glm(home: URL) -> AccountObservationSource {
        let store = AccountService.glm.store(home: home)
        return AccountObservationSource(now: Date.init, enabled: { AccountService.glm.isEnabled },
                                        credential: { store.load() }, fetch: { account, date in
            guard let region = account.region else { return nil }
            return await GLMQuotaReader.fetch(region: region, key: account.key, observedAt: date, calendar: .autoupdatingCurrent)
        }, current: { quotas, date in
            let live = quotas.filter { $0.isCurrent(at: date) }
            return live.isEmpty ? nil : live
        })
    }
}

extension AccountObservationSource where Value == DeepSeekBalance {
    static func deepSeek(home: URL) -> AccountObservationSource {
        let store = AccountService.deepSeek.store(home: home)
        return AccountObservationSource(now: Date.init, enabled: { AccountService.deepSeek.isEnabled },
                                        credential: { store.load() }, fetch: DeepSeekBalance.fetch,
                                        current: { balance, date in balance.isCurrent(at: date) ? balance : nil })
    }
}

/// Account observations share a refresh trigger. They never participate in
/// token attribution or quota history.
protocol QuotaObservingSource: Sendable {
    func refresh() async throws -> Bool
}

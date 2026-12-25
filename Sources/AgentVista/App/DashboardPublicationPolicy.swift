/// Resolves overlapping dashboard results on the main actor. Only DashboardStore
/// applies them to observable state. Revalidation reads committed data, never imports.
@MainActor
final class DashboardPublicationPolicy {
    enum Invalidation { case subscription, collection, rebuild }
    enum Source { case refresh, rebuild, backgroundImport }

    struct Version {
        fileprivate var published: UInt64 = 0
        fileprivate var foreground: UInt64 = 0
        fileprivate var settings: UInt64 = 0
    }

    private let read: @MainActor () async throws -> DashboardDataResult
    private(set) var version = Version()
    var revision: UInt64 { version.published }
    var nextRevision: UInt64 { revision &+ 1 }

    init(read: @escaping @MainActor () async throws -> DashboardDataResult) {
        self.read = read
    }

    func advanceRevision() {
        version.published = nextRevision
    }

    func beginForeground() {
        version.foreground &+= 1
    }

    func invalidate(_ reason: Invalidation) {
        // Supersede old settings as soon as the user acts, before any read returns.
        version.settings &+= 1
        if reason != .subscription { beginForeground() }
        if reason == .rebuild { advanceRevision() }
    }

    func acceptsRead(_ started: Version) -> Bool {
        acceptsForeground(started) && started.published == revision
    }

    /// A foreground refresh takes precedence over incidental reads, but cannot
    /// replace data or report an error for a different subscription or collection.
    func acceptsForeground(_ started: Version) -> Bool {
        !Task.isCancelled && started.settings == version.settings
    }

    func receive(
        _ result: DashboardUpdate, from source: Source, since started: Version,
        publish: (DashboardUpdate) -> Void
    ) async throws {
        guard !Task.isCancelled else { return }
        let canPublish: Bool
        switch source {
        case .refresh, .rebuild:
            canPublish = acceptsForeground(started)
        case .backgroundImport:
            if started.foreground != version.foreground { return }
            canPublish = acceptsRead(started)
        }
        if canPublish {
            publish(result)
        } else {
            try await reload(for: source, publish: publish)
        }
    }

    // Start the read version after the observation arrives. A foreground
    // publication during the CLI request no longer requires a second read.
    func reloadForQuota(publish: (DashboardUpdate) -> Void) async throws {
        try await reload(for: nil, retryConflict: true, publish: publish)
    }

    func reloadForPreferences(publish: (DashboardUpdate) -> Void) async throws {
        try await reload(for: nil, publish: publish)
    }

    private func reload(
        for source: Source?, retryConflict: Bool = false, publish: (DashboardUpdate) -> Void
    ) async throws {
        var mayRetry = retryConflict
        repeat {
            let started = version
            let outcome: Result<DashboardDataResult, Error>
            do {
                outcome = .success(try await read())
            } catch {
                outcome = .failure(error)
            }
            guard !Task.isCancelled else { return }
            if source == .backgroundImport && started.foreground != version.foreground { return }
            if acceptsRead(started) {
                publish(DashboardUpdate(aggregate: try outcome.get()))
                return
            }
            // Allow one retry for a conflict during the quota read. Only a
            // rebuild must keep retrying until the latest settings are read.
            guard source == .rebuild || mayRetry else { return }
            mayRetry = false
        } while !Task.isCancelled
    }
}

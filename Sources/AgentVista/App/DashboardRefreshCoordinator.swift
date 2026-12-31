import Foundation

/// Coordinates work on the main actor. The store owns the published state and the data client.
@MainActor
final class DashboardRefreshCoordinator {
    typealias Sleeper = @Sendable (Duration) async throws -> Void
    typealias Operation = @MainActor () async -> Void

    private enum Startup {
        case idle
        case starting(Task<Void, Never>)
        case ready
    }

    private let interval: Duration
    private let sleeper: Sleeper
    private var startup: Startup = .idle
    private var refreshTask: Task<Void, Never>?
    private var activeScope: DashboardRefreshScope = .all
    private var rebuildTask: Task<Void, Never>?
    private var automaticTask: Task<Void, Never>?

    init(interval: Duration, sleeper: @escaping Sleeper) {
        self.interval = interval
        self.sleeper = sleeper
    }

    var hasPendingWork: Bool { refreshTask != nil || rebuildTask != nil }

    func start(_ operation: @escaping Operation) async {
        switch startup {
        case .ready:
            return
        case .starting(let task):
            await task.value
        case .idle:
            let task = Task { [weak self] in
                await operation()
                self?.startup = .ready
            }
            startup = .starting(task)
            await task.value
        }
    }

    func refresh(in scope: DashboardRefreshScope, _ operation: @escaping Operation) async {
        if let rebuildTask {
            await rebuildTask.value
            return
        }
        if let active = refreshTask {
            let covered = activeScope.covers(scope)
            await active.value
            // A manual refresh must also reach services omitted by an in-flight poll.
            if !covered, !Task.isCancelled { await refresh(in: scope, operation) }
            return
        }
        activeScope = scope
        let task = Task { [weak self] in
            defer { self?.refreshTask = nil }
            await operation()
        }
        refreshTask = task
        await task.value
    }

    func rebuild(_ operation: @escaping Operation) async {
        if let rebuildTask {
            await rebuildTask.value
            return
        }
        // Reserve the rebuild before suspending. Later refreshes must join it,
        // even while the previous incremental import is finishing.
        let task = Task { [weak self, refreshTask] in
            defer { self?.rebuildTask = nil }
            await refreshTask?.value
            guard !Task.isCancelled else { return }
            await operation()
        }
        rebuildTask = task
        await task.value
    }

    func updateAutomaticRefresh(enabled: Bool, refresh: @escaping Operation) {
        guard enabled else {
            automaticTask?.cancel()
            automaticTask = nil
            return
        }
        guard case .ready = startup, automaticTask == nil else { return }
        automaticTask = Task { [interval, sleeper] in
            await Self.poll(every: interval, sleeper: sleeper, whileEnabled: { true }, refresh: refresh)
        }
    }

    // SwiftUI owns this task and cancels it when the popover closes.
    func refreshWhileMenuBarIsPresented(whileEnabled: () -> Bool, refresh: Operation) async {
        await Self.poll(every: .seconds(5), sleeper: sleeper, whileEnabled: whileEnabled, refresh: refresh)
    }

    private static func poll(
        every interval: Duration, sleeper: Sleeper, whileEnabled: () -> Bool, refresh: Operation
    ) async {
        while !Task.isCancelled && whileEnabled() {
            do {
                try await sleeper(interval)
            } catch {
                return
            }
            guard !Task.isCancelled, whileEnabled() else { return }
            await refresh()
        }
    }

    deinit {
        if case .starting(let task) = startup { task.cancel() }
        automaticTask?.cancel()
        refreshTask?.cancel()
        rebuildTask?.cancel()
    }
}

import XCTest
@testable import AgentVista

@MainActor
final class UsageSourcesTests: XCTestCase {
    func testSourcePriorityAndRebuildOrderAreIndependentOfRegistrationOrder() async throws {
        let log = SourceLog()
        let sources = UsageSources([
            TestUsageSource(provider: .codex, publishesEarly: false, log: log),
            TestUsageSource(provider: .antigravity, publishesEarly: true, log: log)
        ])

        let early = try await sources.run(.refresh(.foreground), earlyOnly: true)
        XCTAssertEqual(Array(early.keys), [.antigravity])
        let history = try await sources.run(.refresh(.history))
        XCTAssertEqual(history[.antigravity]?.scope, .history)
        XCTAssertEqual(history[.codex]?.scope, .history)
        _ = try await sources.run(.rebuild { _ in })
        let metadata = try await sources.threadMetadata(reuseCached: true)
        XCTAssertEqual(metadata.displayTitlesByThreadID, ["agy:thread": "Antigravity", "thread": "Codex"])
        let events = await log.events
        XCTAssertEqual(events, [
            .refresh(.antigravity, .foreground),
            .refresh(.antigravity, .history), .refresh(.codex, .history),
            .rebuild(.codex), .rebuild(.antigravity),
            .metadata(.antigravity, true), .metadata(.codex, true)
        ])
    }

    func testImmediateConfirmationDependsOnCurrentImportFailures() {
        func needsConfirmation(_ kinds: [ImportIssueKind]) -> Bool {
            ImportResult(
                scope: .foreground, processedFileCount: 0, skippedFileCount: 0,
                issues: kinds.map { ImportIssue(kind: $0, fileID: nil, detail: "fixture") },
                indexHealth: .missing, discoveredFileIDs: []
            ).hasTransientFailure
        }
        XCTAssertFalse(needsConfirmation([]))
        for kind in [ImportIssueKind.decode, .unsupportedFormat, .store] {
            XCTAssertFalse(needsConfirmation([kind]))
        }
        for kind in [ImportIssueKind.discovery, .index, .read] {
            XCTAssertTrue(needsConfirmation([kind]))
            XCTAssertTrue(needsConfirmation([.decode, kind]))
        }
    }

    func testDisabledSourceSkipsImportRebuildAndMetadataReads() async throws {
        let log = SourceLog()
        let sources = UsageSources([
            TestUsageSource(provider: .antigravity, publishesEarly: true, log: log, isEnabled: false)
        ])
        let early = try await sources.run(.refresh(.foreground), earlyOnly: true)
        let history = try await sources.run(.refresh(.history))
        let rebuilt = try await sources.run(.rebuild { _ in })
        let metadata = try await sources.threadMetadata(reuseCached: false)
        let events = await log.events
        XCTAssertFalse(sources.isEnabled(.antigravity))
        XCTAssertTrue(early.isEmpty && history.isEmpty && rebuilt.isEmpty)
        XCTAssertEqual(metadata, UsageThreadMetadata())
        XCTAssertTrue(events.isEmpty)
    }

    func testRetiredChannelDoesNotParticipateInUsageSelection() throws {
        let suite = "UsageSelection-\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "usage.channels.pi")
        XCTAssertEqual(UsageChannel.persisted(from: defaults), .all)
        defaults.set(false, forKey: AppPreferenceKeys.usageChannel(.antigravity))
        XCTAssertEqual(UsageChannel.persisted(from: defaults), .codex)
        defaults.set(true, forKey: "usage.channels.pi")
        defaults.set(false, forKey: AppPreferenceKeys.usageChannel(.codex))
        XCTAssertEqual(UsageChannel.persisted(from: defaults), .noneSelected)
        UsageChannel.deepSeek.save(to: defaults)
        XCTAssertEqual(UsageChannel.persisted(from: defaults), .deepSeek)
    }

    func testProviderIdentityPreservesExistingThreadIDsAndChannelSelection() {
        XCTAssertEqual(UsageProvider.codex.threadID(for: "thread"), "thread")
        XCTAssertEqual(UsageProvider.antigravity.threadID(for: "thread"), "agy:thread")
        for provider in UsageProvider.allCases {
            XCTAssertEqual(UsageProvider(threadID: provider.threadID(for: "thread")), provider)
            let filtered = UsageChannel.all.toggling(provider)
            XCTAssertFalse(filtered.includes(provider))
            XCTAssertEqual(filtered.toggling(provider), .all)
        }
        XCTAssertEqual(UsageChannel(providers: Set(UsageProvider.allCases.reversed())), .all)
    }
}

private actor SourceLog {
    enum Event: Equatable, Sendable {
        case refresh(UsageProvider, ImportScope)
        case rebuild(UsageProvider)
        case metadata(UsageProvider, Bool)
    }

    private(set) var events: [Event] = []
    func record(_ event: Event) { events.append(event) }
}

private struct TestUsageSource: UsageDataSource {
    let provider: UsageProvider
    let publishesEarly: Bool
    let log: SourceLog
    var isEnabled = true

    func run(_ request: UsageImportRequest, earlyOnly: Bool) async -> ImportResult? {
        let scope: ImportScope
        switch request {
        case .refresh(let requestedScope, _):
            scope = requestedScope
            await log.record(.refresh(provider, scope))
        case .rebuild:
            scope = .history
            await log.record(.rebuild(provider))
        }
        return ImportResult(scope: scope, processedFileCount: 0, skippedFileCount: 0, issues: [],
                            indexHealth: .missing, discoveredFileIDs: [])
    }

    func threadMetadata(reuseCached: Bool) async -> UsageThreadMetadata {
        await log.record(.metadata(provider, reuseCached))
        return UsageThreadMetadata(displayTitlesByThreadID: [provider.threadID(for: "thread"): provider.displayName])
    }
}

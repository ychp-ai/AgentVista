import Foundation
import XCTest
@testable import AgentVista

final class AppIdentityMigrationTests: XCTestCase {
    func testMigrationPreservesCommittedWALDataAndDoesNotOverwriteNewDatabase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let legacyDirectory = root.appendingPathComponent("CodexVista")
        try FileManager.default.createDirectory(at: legacyDirectory, withIntermediateDirectories: true)
        let legacyURL = legacyDirectory.appendingPathComponent("CodexVista.sqlite")
        let legacy = try SQLiteDatabase(url: legacyURL)
        _ = try legacy.query(sql: "PRAGMA journal_mode=WAL")
        _ = try legacy.query(sql: "PRAGMA wal_autocheckpoint=0")
        try legacy.execute(sql: "CREATE TABLE fixture (tokens INTEGER)")
        try legacy.execute(sql: "INSERT INTO fixture VALUES (123)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path + "-wal"))
        let olderDirectory = root.appendingPathComponent("SpendScope")
        try FileManager.default.createDirectory(at: olderDirectory, withIntermediateDirectories: true)
        try Data("obsolete".utf8).write(to: olderDirectory.appendingPathComponent("SpendScope.sqlite"))

        let migratedURL = try AppIdentityMigration.prepareDatabase(applicationSupportURL: root)
        XCTAssertEqual(migratedURL.deletingLastPathComponent().lastPathComponent, "AgentVista")
        XCTAssertEqual(migratedURL.lastPathComponent, "AgentVista.sqlite")
        let migrated = try SQLiteDatabase(url: migratedURL)
        XCTAssertEqual(try migrated.query(sql: "SELECT tokens FROM fixture").first?["tokens"], .integer(123))
        XCTAssertTrue(FileManager.default.fileExists(atPath: legacyURL.path))

        try migrated.execute(sql: "INSERT INTO fixture VALUES (456)")
        try legacy.execute(sql: "INSERT INTO fixture VALUES (789)")
        XCTAssertEqual(try AppIdentityMigration.prepareDatabase(applicationSupportURL: root), migratedURL)
        XCTAssertEqual(try migrated.query(sql: "SELECT tokens FROM fixture ORDER BY tokens").map { $0["tokens"] }, [.integer(123), .integer(456)])
    }

    func testFreshInstallDoesNotCreateAnEmptyMigrationDatabase() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let destination = try AppIdentityMigration.prepareDatabase(applicationSupportURL: root)
        XCTAssertEqual(destination.lastPathComponent, "AgentVista.sqlite")
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.path))
    }

    func testFailedMigrationLeavesNoDestinationAndCanBeRetried() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("SpendScope")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let source = directory.appendingPathComponent("SpendScope.sqlite")
        try Data("invalid database".utf8).write(to: source)
        XCTAssertThrowsError(try AppIdentityMigration.prepareDatabase(applicationSupportURL: root))
        let destinationDirectory = root.appendingPathComponent("AgentVista")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destinationDirectory.path), [])
        XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "invalid database")
        try FileManager.default.removeItem(at: source)
        let repaired = try SQLiteDatabase(url: source)
        try repaired.execute(sql: "CREATE TABLE fixture (tokens INTEGER)")
        let destination = try AppIdentityMigration.prepareDatabase(applicationSupportURL: root)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destination.path))
    }

    func testPreferencesMergeOnlyOnceAndKeepCurrentValues() throws {
        let domain = "AgentVistaMigrationTests.\(UUID().uuidString)"
        let legacyDomain = domain + ".legacy"
        let olderDomain = domain + ".older"
        let domains = [legacyDomain, olderDomain]
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defer {
            defaults.removePersistentDomain(forName: domain)
            defaults.removePersistentDomain(forName: legacyDomain)
            defaults.removePersistentDomain(forName: olderDomain)
        }
        defaults.setPersistentDomain([AppPreferenceKeys.keepsDashboardOnTop: true], forName: olderDomain)
        defaults.setPersistentDomain([
            AppPreferenceKeys.colorScheme: "dark",
            AppPreferenceKeys.skin: "celadon",
            AppPreferenceKeys.antigravityCollectionEnabled: false,
            AppPreferenceKeys.antigravityPlan: "plus",
            "usageReminders.enabled": true,
            "usageReminders.checkpoint.v1": Data([1, 2]),
            AppPreferenceKeys.showsFiveHourQuota: false,
            AppPreferenceKeys.showsWeeklyQuota: true,
            AppPreferenceKeys.automaticRefreshEnabled: false,
            AppPreferenceKeys.firstSubscriptionDate: 123456.0,
            "unrelated": "ignore"
        ], forName: legacyDomain)
        defaults.set("light", forKey: AppPreferenceKeys.colorScheme)
        AppIdentityMigration.migratePreferences(defaults: defaults, destinationDomain: domain, legacyDomains: domains)
        XCTAssertEqual(defaults.string(forKey: AppPreferenceKeys.colorScheme), "light")
        XCTAssertEqual(defaults.string(forKey: AppPreferenceKeys.skin), "celadon")
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKeys.antigravityCollectionEnabled) as? Bool, false)
        XCTAssertEqual(defaults.string(forKey: AppPreferenceKeys.antigravityPlan), "plus")
        XCTAssertNil(defaults.object(forKey: "usageReminders.enabled"))
        XCTAssertNil(defaults.object(forKey: "usageReminders.checkpoint.v1"))
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKeys.showsFiveHourQuota) as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKeys.showsWeeklyQuota) as? Bool, true)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKeys.keepsDashboardOnTop))
        XCTAssertEqual(defaults.object(forKey: AppPreferenceKeys.automaticRefreshEnabled) as? Bool, false)
        XCTAssertEqual(defaults.double(forKey: AppPreferenceKeys.firstSubscriptionDate), 123456.0)
        XCTAssertNil(defaults.object(forKey: "unrelated"))
        defaults.removeObject(forKey: AppPreferenceKeys.firstSubscriptionDate)
        AppIdentityMigration.migratePreferences(defaults: defaults, destinationDomain: domain, legacyDomains: domains)
        XCTAssertNil(defaults.object(forKey: AppPreferenceKeys.firstSubscriptionDate))
        XCTAssertEqual(defaults.persistentDomain(forName: legacyDomain)?[AppPreferenceKeys.colorScheme] as? String, "dark")
    }

    func testQuotaScopeMigrationSeedsSplitKeysFromGlobalTogglesWithoutOverwritingNewChoices() {
        let suite = "QuotaScopeMigration-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Without legacy toggles there is nothing to seed.
        AppIdentityMigration.migrateQuotaScopeDefaults(defaults: defaults)
        XCTAssertNil(defaults.object(forKey: "dashboard.quotas.codexWeekly"))

        defaults.set(false, forKey: AppPreferenceKeys.showsFiveHourQuota)
        defaults.set(true, forKey: AppPreferenceKeys.showsWeeklyQuota)
        AppIdentityMigration.migrateQuotaScopeDefaults(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: "dashboard.quotas.antigravityFiveHour") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: "dashboard.quotas.glmFiveHour") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: "dashboard.quotas.codexWeekly") as? Bool, true)
        XCTAssertEqual(defaults.object(forKey: "menuBar.quotas.antigravityFiveHour") as? Bool, false)
        XCTAssertEqual(defaults.object(forKey: "menuBar.quotas.glmMonthly") as? Bool, true)

        // A choice already made in the new scheme is never overwritten.
        defaults.set(true, forKey: "dashboard.quotas.antigravityFiveHour")
        defaults.set(false, forKey: AppPreferenceKeys.showsFiveHourQuota)
        AppIdentityMigration.migrateQuotaScopeDefaults(defaults: defaults)
        XCTAssertEqual(defaults.object(forKey: "dashboard.quotas.antigravityFiveHour") as? Bool, true)
    }
}

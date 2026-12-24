import Foundation

/// A dashboard reader is confined to its owning actor. Only the writer runs migrations.
class UsageReader {
    let database: SQLiteDatabase

    init(readOnlyURL: URL) throws {
        database = try SQLiteDatabase(url: readOnlyURL, readOnly: true)
    }

    fileprivate init(database: SQLiteDatabase) {
        self.database = database
    }

    /// All SELECTs in one dashboard load see the same committed rows.
    /// The synchronous closure cannot suspend while pinning a WAL snapshot.
    func inReadSnapshot<T>(_ operation: () throws -> T) throws -> T {
        try database.inReadSnapshot(operation)
    }

    func checkedAdd(_ left: Int64, _ right: Int64, context: String) throws -> Int64 {
        let (sum, overflow) = left.addingReportingOverflow(right)
        guard !overflow else {
            throw UsageStoreError.tokenOverflow(context: context)
        }
        return sum
    }
}

/// UsageSources serializes access to the writer across importer actors.
final class UsageStore: UsageReader, @unchecked Sendable {
    init(databaseURL: URL) throws {
        let database = try SQLiteDatabase(url: databaseURL)
        super.init(database: database)
        // The migration transaction opens WAL sidecars before a read-only
        // connection can issue its first SELECT, even for an empty database.
        try database.enableWriteAheadLogging()
        try migrate()
    }
}

enum UsageStoreError: Error, Equatable {
    case unsupportedSchemaVersion(Int64)
    case rebuildRequired(table: String, missingColumns: [String])
    case invalidFileCheckpoint(fileSize: Int64, committedOffset: Int64)
    case invalidUsageComponent(name: String, value: Int64)
    case invalidQuotaRemaining
    case invalidWorkspaceAlias
    case providerIdentityCollision(table: String)
    case providerSourceMismatch
    case inconsistentSourceFile
    case sharedThreadRequiresRebuild(threadID: String)
    case tokenOverflow(context: String)
    case corruptColumn(table: String, column: String, expected: String, actual: SQLiteValue?)
    case corruptEnum(table: String, column: String, value: String)
}

import Foundation

extension Optional where Wrapped == String {
    var sqliteValue: SQLiteValue {
        map(SQLiteValue.text) ?? .null
    }
}

extension Optional where Wrapped == Int64 {
    var sqliteValue: SQLiteValue {
        map(SQLiteValue.integer) ?? .null
    }
}

extension Int64 {
    var sqliteValue: SQLiteValue { .integer(self) }
}

struct SQLiteRow {
    let table: String
    let values: [String: SQLiteValue]

    func requiredInt64(_ column: String) throws -> Int64 {
        guard case let .integer(value)? = values[column] else {
            throw corruptColumn(column, expected: "INTEGER")
        }
        return value
    }

    func optionalInt64(_ column: String) throws -> Int64? {
        switch values[column] {
        case let .integer(value):
            return value
        case .null:
            return nil
        default:
            throw corruptColumn(column, expected: "INTEGER or NULL")
        }
    }

    func requiredDouble(_ column: String) throws -> Double {
        guard case let .real(value)? = values[column] else {
            throw corruptColumn(column, expected: "REAL")
        }
        return value
    }

    func requiredString(_ column: String) throws -> String {
        guard case let .text(value)? = values[column] else {
            throw corruptColumn(column, expected: "TEXT")
        }
        return value
    }

    func optionalString(_ column: String) throws -> String? {
        switch values[column] {
        case let .text(value):
            return value
        case .null:
            return nil
        default:
            throw corruptColumn(column, expected: "TEXT or NULL")
        }
    }

    func requiredEnum<T>(_ column: String, as type: T.Type) throws -> T
    where T: RawRepresentable, T.RawValue == String {
        let value = try requiredString(column)
        guard let result = T(rawValue: value) else {
            throw UsageStoreError.corruptEnum(table: table, column: column, value: value)
        }
        return result
    }

    func optionalEnum<T>(_ column: String, as type: T.Type) throws -> T?
    where T: RawRepresentable, T.RawValue == String {
        guard let value = try optionalString(column) else { return nil }
        guard let result = T(rawValue: value) else {
            throw UsageStoreError.corruptEnum(table: table, column: column, value: value)
        }
        return result
    }

    private func corruptColumn(_ column: String, expected: String) -> UsageStoreError {
        UsageStoreError.corruptColumn(
            table: table,
            column: column,
            expected: expected,
            actual: values[column]
        )
    }
}

enum SQLitePlanResolution {
    static func from(row: SQLiteRow) throws -> PlanResolution {
        guard let result = try optional(from: row) else {
            throw UsageStoreError.corruptColumn(
                table: row.table,
                column: "plan",
                expected: "TEXT",
                actual: row.values["plan"]
            )
        }
        return result
    }

    static func optional(from row: SQLiteRow) throws -> PlanResolution? {
        guard let storedKind = try row.optionalEnum("plan", as: PlanKind.self) else { return nil }
        guard let inferred = try row.optionalInt64("plan_is_inferred"), inferred == 0 || inferred == 1 else {
            throw UsageStoreError.corruptColumn(
                table: row.table,
                column: "plan_is_inferred",
                expected: "INTEGER boolean",
                actual: row.values["plan_is_inferred"]
            )
        }
        let rawValue = try row.optionalString("plan_raw")
        let resolvedRaw = PlanResolver.resolve(rawValue: rawValue)
        if !resolvedRaw.isInferred { return resolvedRaw }
        return PlanResolution(
            kind: storedKind,
            rawValue: rawValue,
            isInferred: inferred == 1
        )
    }
}

import Foundation
import SQLite3

public enum StorageError: Error, Equatable, CustomStringConvertible {
    case cannotOpen(String)
    case corrupted(String)
    case newerSchema(found: Int, supported: Int)
    case sqlite(String)
    case missingDeviceKey
    case keyUnavailable
    case deviceBusy(String)
    case notFound
    case invalidData(String)

    public var description: String {
        switch self {
        case .cannotOpen(let detail): return "Не удалось открыть локальную базу: \(detail)"
        case .corrupted(let detail): return "Локальная база повреждена: \(detail)"
        case .newerSchema(let found, let supported):
            return "База создана более новой версией (схема \(found), поддерживается \(supported))."
        case .sqlite(let detail): return "Ошибка локальной базы: \(detail)"
        case .missingDeviceKey: return "Не найден ключ устройства."
        case .keyUnavailable: return "Ключ устройства недоступен. Восстановите доступ к связке ключей."
        case .deviceBusy(let name): return "Телефон \(name) занят заданием или удалением."
        case .notFound: return "Запись не найдена."
        case .invalidData(let detail): return "Некорректные данные: \(detail)"
        }
    }
}

final class SQLiteDatabase {
    private(set) var handle: OpaquePointer?
    let url: URL

    init(url: URL) throws {
        self.url = url
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(url.path, &db, flags, nil)
        guard result == SQLITE_OK, let db else {
            let message = db.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "код \(result)"
            if let db { sqlite3_close(db) }
            throw StorageError.cannotOpen(message)
        }
        handle = db
        sqlite3_busy_timeout(db, 5_000)
        try execute("PRAGMA foreign_keys = ON;")
        try execute("PRAGMA journal_mode = WAL;")
        try execute("PRAGMA synchronous = EXTRA;")
    }

    func close() {
        if let handle {
            sqlite3_close(handle)
            self.handle = nil
        }
    }

    func execute(_ sql: String) throws {
        guard let handle else { throw StorageError.sqlite("соединение закрыто") }
        var errorMessage: UnsafeMutablePointer<CChar>?
        let result = sqlite3_exec(handle, sql, nil, nil, &errorMessage)
        if result != SQLITE_OK {
            let message = errorMessage.map { String(cString: $0) } ?? "код \(result)"
            sqlite3_free(errorMessage)
            throw StorageError.sqlite(message)
        }
    }

    func run(_ sql: String, bind: [SQLiteValue] = []) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bindValues(statement, bind)
        let result = sqlite3_step(statement)
        guard result == SQLITE_DONE || result == SQLITE_ROW else {
            throw StorageError.sqlite(lastErrorMessage)
        }
    }

    /// В пакетной операции готовим запрос один раз. Подходит для записи или чтения одной строки.
    func withStatement<T>(
        _ sql: String, map: @escaping (SQLiteRow) -> T,
        _ body: (([SQLiteValue]) throws -> T?) throws -> Void
    ) throws {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try body { values in
            defer {
                sqlite3_reset(statement)
                sqlite3_clear_bindings(statement)
            }
            try bindValues(statement, values)
            switch sqlite3_step(statement) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW: return map(SQLiteRow(statement: statement))
            default: throw StorageError.sqlite(lastErrorMessage)
            }
        }
    }

    var lastInsertRowID: Int64 {
        guard let handle else { return 0 }
        return sqlite3_last_insert_rowid(handle)
    }

    var lastErrorMessage: String {
        guard let handle else { return "соединение закрыто" }
        return String(cString: sqlite3_errmsg(handle))
    }

    func query<T>(_ sql: String, bind: [SQLiteValue] = [], map: (SQLiteRow) throws -> T) throws -> [T] {
        let statement = try prepare(sql)
        defer { sqlite3_finalize(statement) }
        try bindValues(statement, bind)
        var rows: [T] = []
        while true {
            let result = sqlite3_step(statement)
            if result == SQLITE_ROW {
                rows.append(try map(SQLiteRow(statement: statement)))
            } else if result == SQLITE_DONE {
                break
            } else {
                throw StorageError.sqlite(lastErrorMessage)
            }
        }
        return rows
    }

    func queryOne<T>(_ sql: String, bind: [SQLiteValue] = [], map: (SQLiteRow) throws -> T) throws -> T? {
        try query(sql, bind: bind, map: map).first
    }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try execute("COMMIT;")
            return result
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer {
        guard let handle else { throw StorageError.sqlite("соединение закрыто") }
        var statement: OpaquePointer?
        let result = sqlite3_prepare_v2(handle, sql, -1, &statement, nil)
        guard result == SQLITE_OK, let statement else {
            throw StorageError.sqlite(lastErrorMessage)
        }
        return statement
    }

    private func bindValues(_ statement: OpaquePointer, _ values: [SQLiteValue]) throws {
        for (index, value) in values.enumerated() {
            let position = Int32(index + 1)
            let result: Int32
            switch value {
            case .null:
                result = sqlite3_bind_null(statement, position)
            case .int(let number):
                result = sqlite3_bind_int64(statement, position, number)
            case .double(let number):
                result = sqlite3_bind_double(statement, position, number)
            case .text(let text):
                result = sqlite3_bind_text(statement, position, text, -1, SQLITE_TRANSIENT)
            case .blob(let data):
                result = data.withUnsafeBytes { buffer in
                    sqlite3_bind_blob(statement, position, buffer.baseAddress, Int32(buffer.count), SQLITE_TRANSIENT)
                }
            }
            guard result == SQLITE_OK else {
                throw StorageError.sqlite("не удалось связать параметр \(index + 1)")
            }
        }
    }
}

enum SQLiteValue {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)

    init(_ value: String?) {
        if let value { self = .text(value) } else { self = .null }
    }

    init(_ value: Int64?) {
        if let value { self = .int(value) } else { self = .null }
    }

    init(_ value: Int?) {
        if let value { self = .int(Int64(value)) } else { self = .null }
    }

    init(_ value: Double?) {
        if let value { self = .double(value) } else { self = .null }
    }

    init(_ value: Bool) {
        self = .int(value ? 1 : 0)
    }

    init(date: Date?) {
        if let date { self = .double(date.timeIntervalSince1970) } else { self = .null }
    }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

struct SQLiteRow {
    let statement: OpaquePointer

    func text(_ index: Int32) -> String? {
        guard let pointer = sqlite3_column_text(statement, index) else { return nil }
        return String(cString: pointer)
    }

    func requiredText(_ index: Int32) throws -> String {
        guard let value = text(index) else {
            throw StorageError.invalidData("пустое обязательное поле \(index)")
        }
        return value
    }

    func int(_ index: Int32) -> Int64? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_int64(statement, index)
    }

    func double(_ index: Int32) -> Double? {
        guard sqlite3_column_type(statement, index) != SQLITE_NULL else { return nil }
        return sqlite3_column_double(statement, index)
    }

    func bool(_ index: Int32) -> Bool? {
        int(index).map { $0 != 0 }
    }

    func date(_ index: Int32) -> Date? {
        double(index).map(Date.init(timeIntervalSince1970:))
    }

    func data(_ index: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(statement, index) else { return nil }
        let count = Int(sqlite3_column_bytes(statement, index))
        return Data(bytes: bytes, count: count)
    }
}

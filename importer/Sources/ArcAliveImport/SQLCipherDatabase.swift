import CSQLCipher
import Foundation

public enum SQLValue: Equatable {
    case null
    case integer(Int64)
    case real(Double)
    case text(String)
    case blob(Data)

    public var string: String? {
        switch self {
        case .text(let s): return s
        case .integer(let i): return String(i)
        case .real(let d): return String(d)
        default: return nil
        }
    }

    public var int: Int64? {
        switch self {
        case .integer(let i): return i
        case .real(let d): return Int64(d)
        case .text(let s): return Int64(s)
        default: return nil
        }
    }

    public var double: Double? {
        switch self {
        case .integer(let i): return Double(i)
        case .real(let d): return d
        case .text(let s): return Double(s)
        default: return nil
        }
    }

    public var isNull: Bool { self == .null }
}

public typealias SQLRow = [String: SQLValue]

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A SQLCipher connection keyed with a raw key. The key bytes are handed to
/// SQLCipher and not kept by this object.
public final class SQLCipherDatabase {
    private var handle: OpaquePointer?
    public let path: String

    public init(path: String, rawKey: Data?, create: Bool = false) throws {
        self.path = path
        var db: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | (create ? SQLITE_OPEN_CREATE : 0) | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &db, flags, nil)
        guard rc == SQLITE_OK, let db else {
            if let db { sqlite3_close_v2(db) }
            throw ImportError.database("cannot open \(path) (\(rc))")
        }
        handle = db
        if let rawKey {
            let keyed = rawKey.withUnsafeBytes { sqlite3_key(db, $0.baseAddress, Int32(rawKey.count)) }
            guard keyed == SQLITE_OK else {
                close()
                throw ImportError.database("cannot key \(path) (\(keyed))")
            }
        }
        do {
            _ = try query("SELECT count(*) AS n FROM sqlite_master")
        } catch {
            close()
            throw ImportError.wrongKey(path)
        }
    }

    deinit { close() }

    public func close() {
        if let handle { sqlite3_close_v2(handle) }
        handle = nil
    }

    public static var cipherVersion: String? {
        guard let db = try? SQLCipherDatabase(path: ":memory:", rawKey: nil, create: true),
              let row = try? db.query("PRAGMA cipher_version").first else { return nil }
        return row.values.first?.string
    }

    public func execute(_ sql: String) throws {
        guard let handle else { throw ImportError.database("closed") }
        var message: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(handle, sql, nil, nil, &message)
        if rc != SQLITE_OK {
            let text = message.map { String(cString: $0) } ?? "error \(rc)"
            sqlite3_free(message)
            throw ImportError.database(text)
        }
    }

    public func run(_ sql: String, _ bindings: [SQLValue]) throws {
        _ = try query(sql, bindings)
    }

    public func query(_ sql: String, _ bindings: [SQLValue] = []) throws -> [SQLRow] {
        guard let handle else { throw ImportError.database("closed") }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ImportError.database(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        for (offset, value) in bindings.enumerated() {
            let index = Int32(offset + 1)
            switch value {
            case .null: sqlite3_bind_null(statement, index)
            case .integer(let i): sqlite3_bind_int64(statement, index, i)
            case .real(let d): sqlite3_bind_double(statement, index, d)
            case .text(let s): sqlite3_bind_text(statement, index, s, -1, SQLITE_TRANSIENT_DESTRUCTOR)
            case .blob(let data):
                _ = data.withUnsafeBytes { sqlite3_bind_blob(statement, index, $0.baseAddress, Int32(data.count), SQLITE_TRANSIENT_DESTRUCTOR) }
            }
        }
        var rows: [SQLRow] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_DONE { break }
            guard step == SQLITE_ROW else { throw ImportError.database(String(cString: sqlite3_errmsg(handle))) }
            var row: SQLRow = [:]
            for column in 0..<sqlite3_column_count(statement) {
                let name = String(cString: sqlite3_column_name(statement, column))
                switch sqlite3_column_type(statement, column) {
                case SQLITE_INTEGER: row[name] = .integer(sqlite3_column_int64(statement, column))
                case SQLITE_FLOAT: row[name] = .real(sqlite3_column_double(statement, column))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(statement, column)))
                case SQLITE_BLOB:
                    let count = Int(sqlite3_column_bytes(statement, column))
                    if let bytes = sqlite3_column_blob(statement, column) {
                        row[name] = .blob(Data(bytes: bytes, count: count))
                    } else {
                        row[name] = .blob(Data())
                    }
                default: row[name] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }

    public func tableNames() throws -> Set<String> {
        Set(try query("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0["name"]?.string })
    }

    public func columnNames(_ table: String) throws -> Set<String> {
        Set(try query("PRAGMA table_info(\"\(table)\")").compactMap { $0["name"]?.string })
    }
}

import CSQLite
import Foundation

/// A minimal SQLite connection. Other apps' databases (Logos) are only ever opened read-only.
public final class SQLiteDB {
    public enum Value: Equatable, Sendable {
        case null, int(Int64), double(Double), text(String), blob(Data)

        public var string: String? {
            switch self {
            case .text(let s): return s
            case .int(let i): return String(i)
            case .double(let d): return String(d)
            case .blob(let d): return String(data: d, encoding: .utf8)
            case .null: return nil
            }
        }
        public var int: Int64? {
            switch self {
            case .int(let i): return i
            case .double(let d): return Int64(d)
            case .text(let s): return Int64(s)
            default: return nil
            }
        }
    }

    public struct SQLiteError: Error, LocalizedError, Equatable {
        public let code: Int32
        public let message: String
        public var errorDescription: String? { "SQLite \(code): \(message)" }
        /// The file is being written by its app right now – try again a little later.
        public var isBusy: Bool { code == SQLITE_BUSY || code == SQLITE_LOCKED }
    }

    private var handle: OpaquePointer?

    /// `readOnly`: never writes, never creates, never changes the journal (safe on another app's file).
    public init(path: String, readOnly: Bool = true) throws {
        let flags = readOnly ? (SQLITE_OPEN_READONLY | SQLITE_OPEN_URI) : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        var url = path
        if readOnly {
            var c = URLComponents()
            c.scheme = "file"
            c.path = path
            c.queryItems = [URLQueryItem(name: "mode", value: "ro")]
            url = c.string ?? "file:\(path)?mode=ro"
        }
        let rc = sqlite3_open_v2(url, &handle, flags, nil)
        guard rc == SQLITE_OK else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            sqlite3_close(handle)
            handle = nil
            throw SQLiteError(code: rc, message: msg)
        }
        sqlite3_busy_timeout(handle, 2000)
    }

    deinit { sqlite3_close(handle) }

    /// Run a query; rows as column name → value.
    public func query(_ sql: String, _ args: [Value] = []) throws -> [[String: Value]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK else { throw lastError() }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case .null: sqlite3_bind_null(stmt, idx)
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .double(let v): sqlite3_bind_double(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, transient)
            case .blob(let v): _ = v.withUnsafeBytes { sqlite3_bind_blob(stmt, idx, $0.baseAddress, Int32(v.count), transient) }
            }
        }
        var rows: [[String: Value]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw lastError(rc) }
            var row: [String: Value] = [:]
            for c in 0..<sqlite3_column_count(stmt) {
                let name = String(cString: sqlite3_column_name(stmt, c))
                switch sqlite3_column_type(stmt, c) {
                case SQLITE_INTEGER: row[name] = .int(sqlite3_column_int64(stmt, c))
                case SQLITE_FLOAT: row[name] = .double(sqlite3_column_double(stmt, c))
                case SQLITE_TEXT: row[name] = .text(String(cString: sqlite3_column_text(stmt, c)))
                case SQLITE_BLOB:
                    let n = Int(sqlite3_column_bytes(stmt, c))
                    row[name] = n > 0 ? .blob(Data(bytes: sqlite3_column_blob(stmt, c), count: n)) : .blob(Data())
                default: row[name] = .null
                }
            }
            rows.append(row)
        }
        return rows
    }

    public func execute(_ sql: String, _ args: [Value] = []) throws { _ = try query(sql, args) }

    /// Column names of a table (empty if it does not exist).
    public func columns(of table: String) throws -> Set<String> {
        Set(try query("PRAGMA table_info(\"\(table.replacingOccurrences(of: "\"", with: ""))\")").compactMap { $0["name"]?.string })
    }

    private func lastError(_ rc: Int32? = nil) -> SQLiteError {
        SQLiteError(code: rc ?? sqlite3_errcode(handle), message: String(cString: sqlite3_errmsg(handle)))
    }
}

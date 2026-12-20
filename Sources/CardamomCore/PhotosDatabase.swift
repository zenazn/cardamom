import Foundation
import SQLite3

/// Strictly read-only access to the Photos library's own catalogue (Photos.sqlite).
/// The layout is undocumented and may change between macOS versions, so every use
/// must tolerate failure. The database is opened read-only; no statement here writes.
public final class PhotosDatabase {
    private var db: OpaquePointer?

    public static var defaultURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Pictures/Photos Library.photoslibrary/database/Photos.sqlite")
    }

    public init(url: URL = PhotosDatabase.defaultURL) throws {
        let uri = "file:" + (url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path) + "?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(db); db = nil
            throw LedgerError(message: "Can't open Photos database: \(msg)")
        }
        sqlite3_exec(db, "PRAGMA query_only=ON", nil, nil, nil)
        sqlite3_busy_timeout(db, 3000)
    }

    deinit { sqlite3_close(db) }

    /// Runs a SELECT and returns rows as strings (NULL → "NULL").
    public func query(_ sql: String) throws -> [[String]] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw LedgerError(message: String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_stmt_readonly(stmt) != 0 else { throw LedgerError(message: "refusing non-read-only statement") }
        var rows: [[String]] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw LedgerError(message: String(cString: sqlite3_errmsg(db))) }
            rows.append((0..<sqlite3_column_count(stmt)).map { i in
                sqlite3_column_text(stmt, i).map { String(cString: $0) } ?? "NULL"
            })
        }
        return rows
    }
}

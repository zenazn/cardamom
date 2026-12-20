import Foundation
import SQLite3

public struct LedgerError: Error, LocalizedError {
    public let message: String
    public var errorDescription: String? { message }
}

public enum DeliveryStatus: String, Sendable {
    /// We copied the file to the destination.
    case copied
    /// The destination already had the file when we looked.
    case present
    /// The user said "treat as imported" without copying.
    case marked
}

public struct Delivery: Sendable {
    public let status: DeliveryStatus
    /// Absolute path (folder destinations) or Photos local identifier.
    public let ref: String
}

/// The small SQLite database kept on each card at `.cardamom/ledger.sqlite`.
/// It identifies the card and records which file was delivered to which destination.
/// Rows are only ever inserted or replaced; nothing here touches the photos themselves.
public final class Ledger {
    public static let dirName = ".cardamom"
    public static let fileName = "ledger.sqlite"

    private var db: OpaquePointer?
    /// Recursive so a whole transaction (recordAll) can hold it while its statements run.
    private let lock = NSRecursiveLock()
    public let url: URL

    public static func url(forCard root: URL) -> URL {
        root.appendingPathComponent(dirName, isDirectory: true).appendingPathComponent(fileName)
    }

    public static func exists(onCard root: URL) -> Bool {
        FileManager.default.fileExists(atPath: url(forCard: root).path)
    }

    /// Opens the ledger on a card, creating it when `create` is true.
    public convenience init(card root: URL, create: Bool) throws {
        let url = Ledger.url(forCard: root)
        if create {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try self.init(url: url, create: create)
    }

    public init(url: URL, create: Bool) throws {
        self.url = url
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | (create ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(db)
            db = nil
            throw LedgerError(message: "Can't open the card's ledger: \(msg)")
        }
        sqlite3_busy_timeout(db, 5000)
        // Rollback journal (not WAL): cards are exFAT/FAT32 and may be yanked.
        try exec("PRAGMA journal_mode=DELETE")
        try exec("PRAGMA synchronous=FULL")
        try exec("""
            CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE IF NOT EXISTS deliveries (
                rel_path TEXT NOT NULL,
                size INTEGER NOT NULL,
                mtime INTEGER NOT NULL,
                dest_id TEXT NOT NULL,
                status TEXT NOT NULL,
                ref TEXT NOT NULL DEFAULT '',
                sha256 TEXT NOT NULL DEFAULT '',
                at INTEGER NOT NULL,
                PRIMARY KEY (rel_path, size, mtime, dest_id)
            );
            """)
        if create, meta("card_id") == nil {
            try setMeta("card_id", UUID().uuidString)
            try setMeta("created", ISO8601DateFormatter().string(from: Date()))
        }
    }

    deinit { sqlite3_close(db) }

    private func exec(_ sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw LedgerError(message: "Ledger error: \(msg)")
        }
    }

    private static let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    private func run(_ sql: String, _ binds: [Any], row: ((OpaquePointer) -> Void)? = nil) throws {
        lock.lock()
        defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw LedgerError(message: "Ledger error: \(String(cString: sqlite3_errmsg(db)))")
        }
        defer { sqlite3_finalize(stmt) }
        for (i, b) in binds.enumerated() {
            let idx = Int32(i + 1)
            switch b {
            case let s as String: sqlite3_bind_text(stmt, idx, s, -1, Ledger.transient)
            case let n as Int64: sqlite3_bind_int64(stmt, idx, n)
            default: fatalError("unsupported bind")
            }
        }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { row?(stmt) } else if rc == SQLITE_DONE { break } else {
                throw LedgerError(message: "Ledger error: \(String(cString: sqlite3_errmsg(db)))")
            }
        }
    }

    // MARK: Meta

    public func meta(_ key: String) -> String? {
        var out: String?
        try? run("SELECT value FROM meta WHERE key = ?", [key]) { out = String(cString: sqlite3_column_text($0, 0)) }
        return out
    }

    public func setMeta(_ key: String, _ value: String) throws {
        try run("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value = excluded.value", [key, value])
    }

    public var cardID: String { meta("card_id") ?? "" }
    public var sourceID: UUID? { meta("source_id").flatMap(UUID.init(uuidString:)) }

    // MARK: Deliveries

    public func deliveries(dest: UUID) -> [FileKey: Delivery] {
        var out: [FileKey: Delivery] = [:]
        try? run("SELECT rel_path, size, mtime, status, ref FROM deliveries WHERE dest_id = ?", [dest.uuidString]) { s in
            let key = FileKey(relPath: String(cString: sqlite3_column_text(s, 0)),
                              size: sqlite3_column_int64(s, 1), mtime: sqlite3_column_int64(s, 2))
            let status = DeliveryStatus(rawValue: String(cString: sqlite3_column_text(s, 3))) ?? .copied
            out[key] = Delivery(status: status, ref: String(cString: sqlite3_column_text(s, 4)))
        }
        return out
    }

    public func record(_ file: CardFile, dest: UUID, status: DeliveryStatus, ref: String, sha256: String = "") throws {
        try run("""
            INSERT OR REPLACE INTO deliveries (rel_path, size, mtime, dest_id, status, ref, sha256, at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?)
            """, [file.relPath, file.size, file.mtime, dest.uuidString, status.rawValue, ref, sha256,
                  Int64(Date().timeIntervalSince1970)])
    }

    /// Record many deliveries in one transaction.
    public func recordAll(_ items: [(CardFile, DeliveryStatus, String)], dest: UUID) throws {
        guard !items.isEmpty else { return }
        // Destinations run in parallel on one connection: only one transaction at a time.
        lock.lock()
        defer { lock.unlock() }
        try exec("BEGIN")
        do {
            for (f, status, ref) in items { try record(f, dest: dest, status: status, ref: ref) }
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }
}

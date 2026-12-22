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
    /// The computer that did it (`Computer.id`); empty in ledgers from older versions.
    public let computer: String
}

/// What has been delivered to one destination.
public struct Deliveries: Sendable {
    private struct Name: Hashable { let relPath: String; let size: Int64 }
    private var byName: [Name: [(mtime: Int64, delivery: Delivery)]] = [:]

    public init() {}

    mutating func add(_ key: FileKey, _ delivery: Delivery) {
        byName[Name(relPath: key.relPath, size: key.size), default: []].append((key.mtime, delivery))
    }

    public func find(_ file: CardFile) -> Delivery? {
        guard let all = byName[Name(relPath: file.relPath, size: file.size)] else { return nil }
        return (all.first { $0.mtime == file.mtime } ?? all.first { Deliveries.sameMoment($0.mtime, file.mtime) })?.delivery
    }

    /// Cards usually store local time without a time zone, so the same file can seem to be
    /// hours older or newer on a Mac in another time zone (or after the clocks change).
    /// Zones differ by multiples of 15 minutes; allow for the 2-second steps cards use.
    static func sameMoment(_ a: Int64, _ b: Int64) -> Bool {
        let d = abs(a - b)
        guard d <= 26 * 3600 + 2 else { return false }
        return d % 900 <= 2 || d % 900 >= 898
    }
}

/// The small SQLite database kept on each card at `.cardamom/ledger.sqlite`.
/// It identifies the card, carries the rules that all computers share (see Sharing.swift),
/// and records which file was delivered to which destination.
/// Nothing here touches the photos themselves.
public final class Ledger {
    public static let dirName = ".cardamom"
    public static let fileName = "ledger.sqlite"
    /// Stored as SQLite's user_version. Increase it only for changes that older versions
    /// of the app must not work with; they refuse to open a ledger newer than they know.
    static let version = 2

    private var db: OpaquePointer?
    /// Recursive so a whole transaction (recordAll) can hold it while its statements run.
    private let lock = NSRecursiveLock()
    public let url: URL
    private let computer: Computer
    private var signsRows = true

    public static func url(forCard root: URL) -> URL {
        root.appendingPathComponent(dirName, isDirectory: true).appendingPathComponent(fileName)
    }

    public static func exists(onCard root: URL) -> Bool {
        FileManager.default.fileExists(atPath: url(forCard: root).path)
    }

    /// Opens the ledger on a card, creating it when `create` is true.
    public convenience init(card root: URL, create: Bool, computer: Computer = .current) throws {
        let url = Ledger.url(forCard: root)
        if create {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        }
        try self.init(url: url, create: create, computer: computer)
    }

    public init(url: URL, create: Bool, computer: Computer = .current) throws {
        self.url = url
        self.computer = computer
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX | (create ? SQLITE_OPEN_CREATE : 0)
        guard sqlite3_open_v2(url.path, &db, flags, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(db)
            db = nil
            throw LedgerError(message: "Can't open the card's ledger: \(msg)")
        }
        sqlite3_busy_timeout(db, 5000)
        // Before touching anything: is this something we can trust and understand?
        var version = 0
        var check = ""
        do {
            try run("PRAGMA user_version", []) { version = Int(sqlite3_column_int64($0, 0)) }
            try run("PRAGMA quick_check(1)", []) { check = sqlite3_column_text($0, 0).map { String(cString: $0) } ?? "" }
        } catch {
            // Busy or unreadable isn't the same as damaged.
            guard [SQLITE_CORRUPT, SQLITE_NOTADB].contains(sqlite3_errcode(db)) else { throw error }
        }
        guard check == "ok" else {
            throw LedgerError(message: "This card's import records are damaged, so Cardamom can't tell what has been imported. To start over, delete the hidden “.cardamom” folder on the card. The photos aren't affected.")
        }
        guard version <= Ledger.version else {
            throw LedgerError(message: "This card was last used with a newer version of Cardamom. Update Cardamom on this Mac to use it here.")
        }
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
                computer TEXT NOT NULL DEFAULT '',
                PRIMARY KEY (rel_path, size, mtime, dest_id)
            );
            """)
        try upgrade(from: version)
        if create, meta("card_id") == nil {
            try setMeta("card_id", UUID().uuidString)
            try setMeta("created", ISO8601DateFormatter().string(from: Date()))
        }
    }

    deinit { sqlite3_close(db) }

    private func upgrade(from version: Int) throws {
        guard version < Ledger.version else { return }
        var signed = false
        try run("SELECT 1 FROM pragma_table_info('deliveries') WHERE name = 'computer'", []) { _ in signed = true }
        if !signed, sqlite3_db_readonly(db, "main") == 1 { signsRows = false; return } // locked card: just read it
        try exec("BEGIN")
        do {
            if !signed { try exec("ALTER TABLE deliveries ADD COLUMN computer TEXT NOT NULL DEFAULT ''") }
            try exec("PRAGMA user_version = \(Ledger.version)")
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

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

    // MARK: Sharing between computers

    private static let rulesKey = "rules"
    private static let computerPrefix = "computer:"

    public func state() throws -> CardState {
        var rules: SharedRules?
        var computers: [ComputerRecord] = []
        try run("SELECT key, value FROM meta WHERE key = ? OR key LIKE ?", [Ledger.rulesKey, Ledger.computerPrefix + "%"]) { s in
            let value = Data(String(cString: sqlite3_column_text(s, 1)).utf8)
            if String(cString: sqlite3_column_text(s, 0)) == Ledger.rulesKey {
                rules = try? JSONDecoder().decode(SharedRules.self, from: value)
            } else if let c = try? JSONDecoder().decode(ComputerRecord.self, from: value) {
                computers.append(c)
            }
        }
        return CardState(cardID: cardID, sourceID: sourceID, rules: rules, computers: computers.sorted { $0.name < $1.name })
    }

    /// Writes this computer's view of the source back to the card, if it says anything new.
    /// `old` is the state the source was updated from.
    public func save(_ source: Source, servers: [String: String], over old: CardState) throws {
        func json<T: Encodable>(_ v: T) throws -> String {
            let enc = JSONEncoder()
            enc.outputFormatting = .sortedKeys
            return String(decoding: try enc.encode(v), as: UTF8.self)
        }
        lock.lock()
        defer { lock.unlock() }
        if old.sourceID == source.id {
            let known = old.rules?.source == source.id ? old.rules!.servers.merging(servers) { $1 } : servers
            let rules = SharedRules(source, servers: known)
            if old.rules == nil {
                // First time with a version that signs its work: what's there so far was
                // done by the computer that set the card up, which is this one.
                for d in source.destinations {
                    try run("UPDATE deliveries SET computer = ? WHERE computer = '' AND dest_id = ?", [computer.id, d.id.uuidString])
                }
            }
            if rules != old.rules { try setMeta(Ledger.rulesKey, json(rules)) }
        }
        let record = ComputerRecord(computer, source: source)
        if record.differs(from: old.computers.first { $0.id == computer.id }) {
            try setMeta(Ledger.computerPrefix + computer.id, json(record))
        }
    }

    /// Stops keeping track of what a computer still wants. What it has copied stays on record.
    public func forgetComputer(_ id: String) throws {
        try run("DELETE FROM meta WHERE key = ?", [Ledger.computerPrefix + id])
    }

    // MARK: Deliveries

    /// Throws rather than returning less than everything: a missing row means "copy it".
    public func deliveries(dest: UUID) throws -> Deliveries {
        var out = Deliveries()
        let computer = signsRows ? "computer" : "''"
        try run("SELECT rel_path, size, mtime, status, ref, \(computer) FROM deliveries WHERE dest_id = ?", [dest.uuidString]) { s in
            let key = FileKey(relPath: String(cString: sqlite3_column_text(s, 0)),
                              size: sqlite3_column_int64(s, 1), mtime: sqlite3_column_int64(s, 2))
            let status = DeliveryStatus(rawValue: String(cString: sqlite3_column_text(s, 3))) ?? .copied
            out.add(key, Delivery(status: status, ref: String(cString: sqlite3_column_text(s, 4)),
                                  computer: String(cString: sqlite3_column_text(s, 5))))
        }
        return out
    }

    public func record(_ file: CardFile, dest: UUID, status: DeliveryStatus, ref: String, sha256: String = "") throws {
        try run("""
            INSERT OR REPLACE INTO deliveries (rel_path, size, mtime, dest_id, status, ref, sha256, at, computer)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
            """, [file.relPath, file.size, file.mtime, dest.uuidString, status.rawValue, ref, sha256,
                  Int64(Date().timeIntervalSince1970), computer.id])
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

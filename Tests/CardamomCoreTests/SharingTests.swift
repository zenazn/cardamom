import SQLite3
import XCTest
@testable import CardamomCore

/// One simulated Mac with its own settings, using cards that are plain folders.
private final class Mac {
    let computer: Computer
    var source: Source
    var servers: [String: String] = [:]
    var confirmed: Set<UUID> = []
    /// Edits are dated by this clock, in milliseconds; it can be wrong, as on a real Mac.
    var clock: Int64 = 1_000_000

    init(_ name: String, _ source: Source) {
        computer = Computer(id: "id-\(name)", name: name)
        self.source = source
    }

    /// Inserts a card: what the app does after scanning it.
    @discardableResult
    func insert(_ card: URL) throws -> Ledger {
        let ledger = try Ledger(card: card, create: true, computer: computer)
        if ledger.sourceID == nil { try ledger.setMeta("source_id", source.id.uuidString) }
        let state = try ledger.state()
        source.update(from: state, computer: computer)
        try ledger.save(source, servers: servers, over: state)
        return ledger
    }

    func edit(_ change: (inout Source) -> Void) {
        let old = source
        change(&source)
        clock += 1000
        source.stampEdits(since: old, now: Date(timeIntervalSince1970: Double(clock) / 1000))
    }

    func plan(_ card: URL) throws -> [DestinationPlan] {
        let ledger = try insert(card) // may update `source`
        return Planner(card: card, source: source, ledger: ledger, confirmed: confirmed, computer: computer)
            .plan(files: Scanner.scan(card: card), photos: nil)
    }

    @discardableResult
    func runImport(_ card: URL) throws -> [UUID: DestProgress] {
        let ledger = try insert(card), progress = ImportProgress()
        Engine.run(card: card, plans: try plan(card), ledger: ledger, photos: nil, progress: progress)
        return progress.snapshot()
    }

    var shared: SharedRules { SharedRules(source, servers: [:]) }
}

final class SharingTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("cardamom-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: tmp) }

    private func folder(_ name: String) throws -> URL {
        let url = tmp.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func card(_ name: String = "card", photos: Int = 4) throws -> URL {
        let url = try folder(name), dcim = try folder("\(name)/DCIM/100TEST")
        for i in 0..<photos {
            for (ext, size) in [("ARW", 3000 + i), ("JPG", 1000 + i)] {
                let f = dcim.appendingPathComponent(String(format: "DSC%05d.%@", i + 1, ext))
                try Data(repeating: UInt8(i), count: size).write(to: f)
                try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_000 + Double(i))], ofItemAtPath: f.path)
            }
        }
        return url
    }

    private func rule(_ name: String, _ folder: URL, _ scope: Scope, _ kinds: Set<FileKind> = [.raw, .jpeg]) -> Destination {
        var d = Destination(name: name, type: .folder, kinds: kinds)
        d.folderPath = folder.path
        d.scope = scope
        return d
    }

    private func count(_ folder: URL) -> Int {
        FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)!
            .filter { ["ARW", "JPG"].contains(($0 as! URL).pathExtension) }.count
    }

    // MARK: Importing on two computers

    func testTwoComputersShareTheNASAndKeepTheirOwnDisks() throws {
        let card = try card(), nas = try folder("nas"), diskA = try folder("diskA"), diskB = try folder("diskB")
        let a = Mac("A", Source(name: "Sony"))
        a.edit { $0.destinations = [self.rule("NAS", nas, .everyComputer), self.rule("RAW A", diskA, .thisMac, [.raw])] }
        try a.runImport(card)
        XCTAssertEqual(count(nas), 8)
        XCTAssertEqual(count(diskA), 4)

        // B has never seen this source: it gets the shared rule from the card, and not A's own.
        let state = try Ledger(card: card, create: false, computer: Computer(id: "id-B", name: "B")).state()
        let b = Mac("B", Source(try XCTUnwrap(state.rules)))
        XCTAssertEqual(b.source.id, a.source.id)
        XCTAssertEqual(b.source.destinations.map(\.name), ["NAS"])
        XCTAssertFalse(String(describing: state.rules).contains(diskA.path))

        b.edit { $0.destinations.append(self.rule("RAW B", diskB, .thisMac, [.raw])) }
        var plans = try b.plan(card)
        XCTAssertEqual(plans.map(\.done), [8, 0])
        XCTAssertEqual(plans.map(\.todo.count), [0, 4])
        XCTAssertNil(plans[0].unavailable)

        // Moving A's files around doesn't matter to B, and B's import doesn't matter to A.
        try b.runImport(card)
        XCTAssertEqual(count(nas), 8)
        XCTAssertEqual(count(diskB), 4)
        plans = try a.plan(card)
        XCTAssertEqual(plans.map(\.todo.count), [0, 0])

        // Each can see what the other still wants.
        try Data(count: 777).write(to: card.appendingPathComponent("DCIM/100TEST/DSC00099.ARW"))
        let there = Planner(card: card, source: a.source, ledger: try a.insert(card), computer: a.computer)
            .elsewhere(files: Scanner.scan(card: card))
        XCTAssertEqual(there.map(\.name), ["RAW B"])
        XCTAssertEqual(there.map(\.computer.name), ["B"])
        XCTAssertEqual(there.map(\.waiting), [1])
        XCTAssertEqual(there.map(\.matching), [5])
    }

    func testAnotherDriveWithTheSameNameIsNotTrusted() throws {
        let card = try card(), nas = try folder("nas"), other = tmp.appendingPathComponent("elsewhere")
        let a = Mac("A", Source(name: "Sony"))
        a.edit { $0.destinations = [self.rule("NAS", nas, .everyComputer)] }
        try a.runImport(card)
        try Data(count: 777).write(to: card.appendingPathComponent("DCIM/100TEST/DSC00099.ARW"))

        // Same path, different drive.
        let b = Mac("B", Source(try XCTUnwrap(a.insert(card).state().rules)))
        try FileManager.default.moveItem(at: nas, to: other)
        _ = try folder("nas")
        XCTAssertEqual(try b.plan(card)[0].expectedHere, 8)
        let result = try b.runImport(card)
        XCTAssertEqual(result.values.first?.state, .stopped)
        XCTAssertEqual(count(nas), 0)
        XCTAssertEqual(try a.insert(card).state().computers.count, 2)

        // Confirmed by the user: goes ahead with the new file only.
        b.confirmed = [b.source.destinations[0].id]
        try b.runImport(card)
        XCTAssertEqual(count(nas), 1)
    }

    func testRightDriveNeedsNoConfirmationEvenIfReorganised() throws {
        let card = try card(), nas = try folder("nas")
        let a = Mac("A", Source(name: "Sony"))
        a.edit { $0.destinations = [self.rule("NAS", nas, .everyComputer)] }
        try a.runImport(card)
        for f in ["DSC00001.ARW", "DSC00002.ARW", "DSC00003.JPG"] {
            try FileManager.default.removeItem(at: nas.appendingPathComponent("100TEST/\(f)"))
        }
        let b = Mac("B", Source(try XCTUnwrap(a.insert(card).state().rules)))
        let plan = try b.plan(card)[0]
        XCTAssertNil(plan.unavailable)
        XCTAssertEqual(plan.done, 8) // imported once; deleting a copy doesn't bring it back
    }

    func testOtherComputersUnfinishedCopiesAreLeftAlone() throws {
        let card = try card(), nas = try folder("nas"), dir = try folder("nas/100TEST")
        let fresh = dir.appendingPathComponent(".cardamom-\(UUID().uuidString).partial")
        let stale = dir.appendingPathComponent(".cardamom-\(UUID().uuidString).partial")
        for f in [fresh, stale] { try Data(count: 10).write(to: f) }
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -7200)], ofItemAtPath: stale.path)
        let a = Mac("A", Source(name: "Sony"))
        a.edit { $0.destinations = [self.rule("NAS", nas, .everyComputer)] }
        try a.runImport(card)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: stale.path))
    }

    func testAnotherTimeZoneDoesNotMakeFilesNew() throws {
        let card = try card(), nas = try folder("nas")
        let a = Mac("A", Source(name: "Sony"))
        a.edit { $0.destinations = [self.rule("NAS", nas, .everyComputer)] }
        try a.runImport(card)
        let f = card.appendingPathComponent("DCIM/100TEST/DSC00001.ARW")
        func shift(_ seconds: Double) throws -> Int {
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_790_000_000 + seconds)], ofItemAtPath: f.path)
            try FileManager.default.removeItem(at: nas)
            _ = try folder("nas")
            return try a.plan(card)[0].todo.count
        }
        XCTAssertEqual(try shift(9 * 3600), 0)
        XCTAssertEqual(try shift(-5.5 * 3600 + 1), 0)
        XCTAssertEqual(try shift(1000), 1)          // no time zone does this: a different photo
        XCTAssertEqual(try shift(30 * 3600), 1)
    }

    // MARK: Keeping rules in step

    func testLatestEditWinsAndDeletedRulesStayDeleted() throws {
        let card1 = try card("card1", photos: 0), card2 = try card("card2", photos: 0), nas = try folder("nas")
        let a = Mac("A", Source(name: "Sony"))
        a.edit { $0.destinations = [self.rule("NAS", nas, .everyComputer), self.rule("Old", nas, .everyComputer)] }
        // B lists them by name, so NAS comes first there too.
        try a.insert(card1)
        try a.insert(card2)
        let b = Mac("B", Source(try XCTUnwrap(a.insert(card1).state().rules)))

        a.clock = 5_000_000
        a.edit { $0.destinations.remove(at: 1); $0.destinations[0].template = "from A" }
        b.clock = 6_000_000
        b.edit { $0.destinations[0].template = "from B"; $0.name = "Sony A7" }
        b.edit { $0.destinations[0].enabled = false }
        try a.insert(card1)
        try b.insert(card1)
        try a.insert(card1)
        // card2 still has the old rules, including the deleted one.
        try b.insert(card2)
        try a.insert(card2)
        for m in [a, b] {
            XCTAssertEqual(m.source.destinations.map(\.template), ["from B"])
            XCTAssertEqual(m.source.name, "Sony A7")
        }
        XCTAssertEqual(a.source.destinations[0].enabled, true) // turning it off on B is B's business
        XCTAssertEqual(b.source.destinations[0].enabled, false)
    }

    func testAnEditWinsOverWhatItReplacedDespiteASlowClock() throws {
        let card = try card(photos: 0), nas = try folder("nas")
        let a = Mac("A", Source(name: "Sony"))
        a.clock = 9_000_000_000
        a.edit { $0.destinations = [self.rule("NAS", nas, .everyComputer)] }
        try a.insert(card)
        let b = Mac("B", Source(try XCTUnwrap(a.insert(card).state().rules)))
        b.clock = 0
        b.edit { $0.destinations[0].template = "from B" }
        try b.insert(card)
        try a.insert(card)
        XCTAssertEqual(a.source.destinations[0].template, "from B")
        b.edit { $0.destinations = [] }
        try b.insert(card)
        try a.insert(card)
        XCTAssertEqual(a.source.destinations, [])
    }

    func testChangingWhoUsesARule() throws {
        let card = try card(photos: 0), nas = try folder("nas")
        let a = Mac("A", Source(name: "Sony"))
        a.edit { $0.destinations = [self.rule("SSD", nas, .everyComputer)] }
        try a.insert(card)
        let b = Mac("B", Source(try XCTUnwrap(a.insert(card).state().rules)))
        try b.insert(card)
        a.edit { $0.destinations[0].scope = .thisMac }
        try a.insert(card)
        try b.insert(card)
        try a.insert(card)
        XCTAssertEqual(a.source.destinations.map(\.scope), [.thisMac])
        XCTAssertEqual(b.source.destinations, [])
        a.edit { $0.destinations[0].scope = .everyComputer }
        try a.insert(card)
        try b.insert(card)
        XCTAssertEqual(b.source.destinations.map(\.name), ["SSD"])
    }

    /// Any order of edits and card swaps ends with everyone agreeing.
    func testEveryoneAgreesInTheEnd() throws {
        var rng = SystemRandomNumberGenerator()
        for _ in 0..<40 {
            let cards = try (0..<2).map { _ in try card(UUID().uuidString, photos: 0) }
            let nas = try folder("nas")
            let first = Mac("0", Source(name: "Sony"))
            try cards.forEach { try first.insert($0) }
            let rules = try XCTUnwrap(first.insert(cards[0]).state().rules)
            let macs = [first] + ["1", "2"].map { Mac($0, Source(rules)) }
            for m in macs { m.clock = .random(in: 0...3_000_000) }
            for step in 0..<40 {
                let m = macs.randomElement(using: &rng)!
                switch Int.random(in: 0..<7) {
                case 0: m.edit { $0.destinations.append(self.rule("rule \(step)", nas, .everyComputer)) }
                case 1: m.edit { s in if let i = s.destinations.indices.randomElement() { s.destinations[i].template = "\(step)" } }
                case 2: m.edit { s in if let i = s.destinations.indices.randomElement() { s.destinations.remove(at: i) } }
                case 3: m.edit { $0.name = "name \(step)" }
                default: try m.insert(cards.randomElement(using: &rng)!)
                }
            }
            for _ in 0..<3 { for m in macs { for c in cards { try m.insert(c) } } }
            XCTAssertEqual(macs[0].shared, macs[1].shared)
            XCTAssertEqual(macs[0].shared, macs[2].shared)
            for c in cards { XCTAssertEqual(try macs[0].insert(c).state().rules, macs[0].shared) }
        }
    }

    func testAddressesTravelWithoutUserNames() throws {
        var s = Source(name: "Sony"), d = Destination(name: "NAS", type: .folder, kinds: [.raw])
        d.folderPath = "/Volumes/photos/sony"
        d.scope = .everyComputer
        s.destinations = [d]
        let r = SharedRules(s, servers: ["/Volumes/photos": "smb://me:secret@nas._smb._tcp.local/photos", "/Volumes/private": "smb://nas/private"])
        XCTAssertEqual(r.servers, ["/Volumes/photos": "smb://nas._smb._tcp.local/photos"])
    }

    // MARK: Copied settings

    func testSettingsCopiedFromAnotherMac() throws {
        let nas = try folder("nas"), store = ConfigStore(url: tmp.appendingPathComponent("config.json"))
        var cfg = store.load(for: Computer(id: "A", name: "A"))
        var s = Source(name: "Sony")
        s.destinations = [rule("NAS", nas, .everyComputer), rule("RAW", nas, .thisMac)]
        cfg.sources = [s]
        cfg.confirmed = [s.destinations[0].id]
        try store.save(cfg)
        XCTAssertEqual(store.load(for: Computer(id: "A", name: "A")).sources, [s])
        let b = store.load(for: Computer(id: "B", name: "B"))
        XCTAssertEqual(b.sources[0].destinations[0].id, s.destinations[0].id)
        XCTAssertNotEqual(b.sources[0].destinations[1].id, s.destinations[1].id)
        XCTAssertEqual(b.confirmed, [])
        XCTAssertEqual(store.load(for: Computer(id: "B", name: "B")).sources, b.sources) // and it sticks
    }

    func testCardRevealsCopiedSettings() throws {
        let card = try card(), disk = try folder("disk")
        let a = Mac("A", Source(name: "Sony"))
        a.edit { $0.destinations = [self.rule("RAW", disk, .thisMac, [.raw])] }
        try a.runImport(card)
        let b = Mac("B", a.source) // same IDs, but B's disk is empty
        try FileManager.default.removeItem(at: disk)
        _ = try folder("disk")
        XCTAssertEqual(try b.plan(card)[0].todo.count, 4)
        XCTAssertEqual(try a.plan(card)[0].todo.count, 0)
    }

    // MARK: Older and newer versions

    func testConfigFromOlderVersion() throws {
        let store = ConfigStore(url: tmp.appendingPathComponent("config.json"))
        let id = UUID()
        func dest(_ path: String, _ type: String = "folder") -> String {
            """
            {"id":"\(id)","name":"x","type":"\(type)","enabled":true,"kinds":["raw"],"folderPath":"\(path)",\
            "template":"{dcim}","restoreMissing":false,"verify":false,"photosAlbum":""}
            """
        }
        let old = """
        {"sources":[{"id":"\(id)","name":"Sony","cameraModels":["ILCE-7CR"],"autoImport":true,"ejectWhenDone":false,\
        "destinations":[\(dest("/Volumes/photos/sony")),\(dest("/Users/me/Raw")),\(dest("", "photos"))]}]}
        """
        try Data(old.utf8).write(to: store.url)
        let s = store.load().sources[0]
        XCTAssertEqual(s.destinations.map(\.scope), [.everyComputer, .thisMac, .thisMac])
        XCTAssertEqual(s.destinations.map(\.id), [id, id, id])
        XCTAssertTrue(s.autoImport)
    }

    func testUnreadableConfigIsKept() throws {
        let store = ConfigStore(url: tmp.appendingPathComponent("config.json"))
        try Data("{\"sources\": 5}".utf8).write(to: store.url)
        XCTAssertEqual(store.load().sources, [])
        let kept = try FileManager.default.contentsOfDirectory(atPath: tmp.path).filter { $0.hasPrefix("config-unreadable-") }
        XCTAssertEqual(kept.count, 1)
    }

    private func sql(_ card: URL, _ statement: String) {
        var db: OpaquePointer?
        try? FileManager.default.createDirectory(at: card.appendingPathComponent(".cardamom"), withIntermediateDirectories: true)
        XCTAssertEqual(sqlite3_open(Ledger.url(forCard: card).path, &db), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(db, statement, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
    }

    func testLedgerFromOlderVersion() throws {
        let card = try card(), nas = try folder("nas")
        let a = Mac("A", Source(name: "Sony"))
        a.source.destinations = [rule("NAS", nas, .everyComputer)]
        let dest = a.source.destinations[0].id
        // The schema of version 1.0, with one file delivered.
        sql(card, """
            CREATE TABLE meta (key TEXT PRIMARY KEY, value TEXT NOT NULL);
            CREATE TABLE deliveries (rel_path TEXT NOT NULL, size INTEGER NOT NULL, mtime INTEGER NOT NULL, dest_id TEXT NOT NULL,
                status TEXT NOT NULL, ref TEXT NOT NULL DEFAULT '', sha256 TEXT NOT NULL DEFAULT '', at INTEGER NOT NULL,
                PRIMARY KEY (rel_path, size, mtime, dest_id));
            INSERT INTO meta VALUES ('card_id', 'X'), ('source_id', '\(a.source.id.uuidString)');
            INSERT INTO deliveries VALUES ('DCIM/100TEST/DSC00001.ARW', 3000, 1790000000, '\(dest.uuidString)', 'copied', '/gone', '', 1);
            """)
        let plan = try a.plan(card)[0]
        XCTAssertEqual(plan.done, 1)
        XCTAssertNil(plan.unavailable) // A knows its own work, so nothing to confirm
        XCTAssertEqual(try a.insert(card).state().cardID, "X")

        // The old version can still write to it.
        sql(card, "INSERT OR REPLACE INTO deliveries (rel_path, size, mtime, dest_id, status, ref, sha256, at) VALUES ('DCIM/100TEST/DSC00002.ARW', 3001, 1790000001, '\(dest.uuidString)', 'copied', '', '', 2)")
        XCTAssertEqual(try a.plan(card)[0].done, 2)
    }

    func testLedgerFromNewerVersionOrDamagedIsRefusedUntouched() throws {
        let card = try card(photos: 0)
        try Mac("A", Source(name: "Sony")).insert(card)
        sql(card, "PRAGMA user_version = 99")
        let file = Ledger.url(forCard: card)
        var before = try Data(contentsOf: file)
        XCTAssertThrowsError(try Ledger(card: card, create: true)) { XCTAssertTrue($0.localizedDescription.contains("newer version")) }
        XCTAssertEqual(try Data(contentsOf: file), before)

        before = Data("this is not a database, it only looks like a file".utf8) + Data(count: 5000)
        try before.write(to: file)
        XCTAssertThrowsError(try Ledger(card: card, create: true)) { XCTAssertTrue($0.localizedDescription.contains("damaged")) }
        XCTAssertEqual(try Data(contentsOf: file), before)
    }

    func testRulesThisVersionDoesNotKnow() throws {
        var s = Source(name: "Sony")
        s.destinations = [rule("NAS", tmp, .everyComputer)]
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(SharedRules(s, servers: [:]))) as? [String: Any])
        json["destinations"] = (json["destinations"] as! [Any]) + [["id": UUID().uuidString, "type": "hologram"]]
        json["somethingNew"] = 1
        let r = try JSONDecoder().decode(SharedRules.self, from: JSONSerialization.data(withJSONObject: json))
        XCTAssertEqual(r.destinations.map(\.name), ["NAS"])
    }
}

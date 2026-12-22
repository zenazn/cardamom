import Foundation

/// What needs to happen for one destination.
public struct DestinationPlan: Sendable {
    public struct Item: Sendable {
        public let file: CardFile
        /// Folder destinations: directory (relative to the destination root) to copy into.
        public let relDir: String
    }

    public let dest: Destination
    public var unavailable: String?
    /// The drive to connect ("/Volumes/photos") when that's why it is unavailable.
    public var missingVolume: String?
    /// Set (with `unavailable`) when a shared destination doesn't look like the place the
    /// other computers use, until the user confirms it: how many files should be there.
    public var expectedHere: Int?
    /// Files on the card this destination wants.
    public var matching = 0
    /// Already delivered according to the ledger.
    public var done = 0
    /// Not in the ledger, but found sitting in the destination (same name and size).
    public var foundPresent: [(file: CardFile, ref: String)] = []
    public var todo: [Item] = []

    public var todoBytes: Int64 { todo.reduce(0) { $0 + $1.file.size } }
    public var alreadyThere: Int { done + foundPresent.count }
}

/// Cached directory listings (name → size) so presence checks don't stat file by file,
/// which matters on network shares.
final class DirCache {
    private var cache: [String: [String: Int64]] = [:]

    func listing(_ dir: String) -> [String: Int64] {
        if let c = cache[dir] { return c }
        var out: [String: Int64] = [:]
        let url = URL(fileURLWithPath: dir, isDirectory: true)
        if let items = try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey]) {
            for u in items {
                if let v = try? u.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]), v.isRegularFile == true, let s = v.fileSize {
                    out[u.lastPathComponent] = Int64(s)
                }
            }
        }
        cache[dir] = out
        return out
    }
}

public enum Naming {
    /// "DSC1.JPG", 2 → "DSC1 (2).JPG"
    public static func variant(_ name: String, _ n: Int) -> String {
        guard n > 1 else { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        return ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
    }

    /// Finds a file in `listing` that is `name` (or a numbered variant of it) with exactly `size` bytes.
    static func findSame(in listing: [String: Int64], name: String, size: Int64) -> String? {
        var n = 1
        while true {
            let candidate = variant(name, n)
            guard let s = listing[candidate] else { return nil }
            if s == size { return candidate }
            n += 1
        }
    }
}

/// A rule that only another computer uses, and how far it has got with this card.
public struct Elsewhere: Sendable, Identifiable {
    public let id: UUID
    public let name: String
    public let computer: ComputerRecord
    public let matching: Int
    public let waiting: Int
}

public protocol PhotosLookup {
    /// Whether this card file is already in the Photos library.
    func contains(_ file: CardFile) -> Bool
}

public final class Planner {
    private let root: URL
    private let source: Source
    private let ledger: Ledger?
    private let confirmed: Set<UUID>
    private let computer: Computer
    private var dateCache: [FileKey: DateParts] = [:]

    /// `confirmed`: shared destinations known to be the right place on this computer.
    public init(card root: URL, source: Source, ledger: Ledger?, confirmed: Set<UUID> = [], computer: Computer = .current) {
        self.root = root
        self.source = source
        self.ledger = ledger
        self.confirmed = confirmed
        self.computer = computer
    }

    public static func folderUnavailableReason(_ path: String) -> String? {
        if path.isEmpty { return "No folder chosen" }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return missingVolume(path) != nil ? "Not connected" : "Folder not found"
        }
        guard FileManager.default.isWritableFile(atPath: path) else { return "Folder is read-only" }
        return nil
    }

    /// The drive a folder is on, if that drive isn't mounted.
    static func missingVolume(_ path: String) -> String? {
        guard let root = Volumes.root(of: path), !Volumes.isMounted(root) else { return nil }
        return root
    }

    public func plan(files: [CardFile], photos: PhotosLookup?) -> [DestinationPlan] {
        source.destinations.filter(\.enabled).map { plan($0, files: files, photos: photos) }
    }

    /// What other computers still want from this card for themselves.
    public func elsewhere(files: [CardFile]) -> [Elsewhere] {
        guard let ledger, let computers = try? ledger.state().computers else { return [] }
        let ours = Set(source.destinations.map(\.id))
        return computers.filter { $0.id != computer.id }.flatMap { c in
            c.rules.filter { !ours.contains($0.id) }.compactMap { rule in
                guard let delivered = try? ledger.deliveries(dest: rule.id) else { return nil }
                let wanted = files.filter { rule.kinds.contains($0.kind) }
                return Elsewhere(id: rule.id, name: rule.name, computer: c, matching: wanted.count,
                                 waiting: wanted.filter { delivered.find($0) == nil }.count)
            }
        }
    }

    /// Is a shared destination really the same place here as on the other computers?
    /// Another NAS can have a share of the same name, and another Mac another Photos
    /// library. Copying there would mark files as done that the right place never got.
    /// So the first time, look for some of the files the others say they put there.
    /// Returns how many there should be if none can be found.
    private func missingEverything(_ dest: Destination, _ wanted: [CardFile], _ delivered: Deliveries,
                                   isThere: (CardFile, Delivery) -> Bool) -> Int? {
        guard dest.scope == .everyComputer, !confirmed.contains(dest.id) else { return nil }
        let done = wanted.compactMap { f in delivered.find(f).map { (f, $0) } }.filter { $0.1.status != .marked }
        guard !done.isEmpty, !done.contains(where: { $0.1.computer == computer.id }) else { return nil }
        return done.suffix(25).contains(where: isThere) ? nil : done.count
    }

    private func relDir(_ dest: Destination, _ f: CardFile) -> String {
        var date: DateParts?
        if Template.needsDate(dest.template) {
            date = dateCache[f.key] ?? CaptureDate.parts(card: root, file: f)
            dateCache[f.key] = date
        }
        return Template.expand(dest.template, file: f, sourceName: source.name, date: date)
    }

    func plan(_ dest: Destination, files: [CardFile], photos: PhotosLookup?) -> DestinationPlan {
        var plan = DestinationPlan(dest: dest)
        let kinds = dest.effectiveKinds
        let wanted = files.filter { kinds.contains($0.kind) }
        plan.matching = wanted.count
        let delivered: Deliveries
        do { delivered = try ledger?.deliveries(dest: dest.id) ?? Deliveries() } catch {
            plan.unavailable = "Can't read what has been imported (\(error.localizedDescription))"
            return plan
        }

        switch dest.type {
        case .photos:
            for f in wanted {
                if delivered.find(f) != nil { plan.done += 1; continue }
                if let photos, photos.contains(f) {
                    plan.foundPresent.append((f, "library"))
                } else {
                    plan.todo.append(.init(file: f, relDir: ""))
                }
            }
            if let photos { plan.expectedHere = missingEverything(dest, wanted, delivered) { f, _ in photos.contains(f) } }

        case .folder:
            plan.unavailable = Planner.folderUnavailableReason(dest.folderPath)
            let available = plan.unavailable == nil
            if !available { plan.missingVolume = Planner.missingVolume(dest.folderPath) }
            let dirs = DirCache()
            for f in wanted {
                if let d = delivered.find(f) {
                    // Imported before. Only look again for destinations that are kept in sync.
                    if dest.restoreMissing, available, d.status != .marked, !d.ref.isEmpty {
                        let dir = (d.ref as NSString).deletingLastPathComponent
                        if dirs.listing(dir)[(d.ref as NSString).lastPathComponent] == f.size { plan.done += 1; continue }
                        // fall through: missing → look in the place it would go today, else copy again
                    } else {
                        plan.done += 1
                        continue
                    }
                }
                let relDir = relDir(dest, f)
                if available {
                    let absDir = (dest.folderPath as NSString).appendingPathComponent(relDir)
                    if let found = Naming.findSame(in: dirs.listing(absDir), name: f.name, size: f.size) {
                        plan.foundPresent.append((f, (absDir as NSString).appendingPathComponent(found)))
                        continue
                    }
                }
                plan.todo.append(.init(file: f, relDir: relDir))
            }
            if available {
                plan.expectedHere = missingEverything(dest, wanted, delivered) { f, d in
                    let ref = d.ref as NSString
                    if dirs.listing(ref.deletingLastPathComponent)[ref.lastPathComponent] == f.size { return true }
                    let dir = (dest.folderPath as NSString).appendingPathComponent(relDir(dest, f))
                    return Naming.findSame(in: dirs.listing(dir), name: f.name, size: f.size) != nil
                }
            }
        }
        if plan.expectedHere != nil { plan.unavailable = "This may not be the right place" }
        return plan
    }
}

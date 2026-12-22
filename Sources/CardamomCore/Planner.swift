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

public protocol PhotosLookup {
    /// Whether this card file is already in the Photos library.
    func contains(_ file: CardFile) -> Bool
}

public final class Planner {
    private let root: URL
    private let source: Source
    private let ledger: Ledger?
    private var dateCache: [FileKey: DateParts] = [:]

    public init(card root: URL, source: Source, ledger: Ledger?) {
        self.root = root
        self.source = source
        self.ledger = ledger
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

    func plan(_ dest: Destination, files: [CardFile], photos: PhotosLookup?) -> DestinationPlan {
        var plan = DestinationPlan(dest: dest)
        let kinds = dest.effectiveKinds
        let wanted = files.filter { kinds.contains($0.kind) }
        plan.matching = wanted.count
        let delivered = ledger?.deliveries(dest: dest.id) ?? [:]

        switch dest.type {
        case .photos:
            for f in wanted {
                if delivered[f.key] != nil { plan.done += 1; continue }
                if let photos, photos.contains(f) {
                    plan.foundPresent.append((f, "library"))
                } else {
                    plan.todo.append(.init(file: f, relDir: ""))
                }
            }

        case .folder:
            plan.unavailable = Planner.folderUnavailableReason(dest.folderPath)
            let available = plan.unavailable == nil
            if !available { plan.missingVolume = Planner.missingVolume(dest.folderPath) }
            let dirs = DirCache()
            let needsDate = Template.needsDate(dest.template)
            for f in wanted {
                if let d = delivered[f.key] {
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
                var date: DateParts?
                if needsDate {
                    if let c = dateCache[f.key] { date = c } else {
                        let p = CaptureDate.parts(card: root, file: f)
                        dateCache[f.key] = p
                        date = p
                    }
                }
                let relDir = Template.expand(dest.template, file: f, sourceName: source.name, date: date)
                if available {
                    let absDir = (dest.folderPath as NSString).appendingPathComponent(relDir)
                    if let found = Naming.findSame(in: dirs.listing(absDir), name: f.name, size: f.size) {
                        plan.foundPresent.append((f, (absDir as NSString).appendingPathComponent(found)))
                        continue
                    }
                }
                plan.todo.append(.init(file: f, relDir: relDir))
            }
        }
        return plan
    }
}

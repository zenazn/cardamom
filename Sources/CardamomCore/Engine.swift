import Foundation

public protocol PhotosImporting {
    /// Adds one file to the Photos library and returns the new asset's identifier.
    func importFile(at url: URL, kind: FileKind, album: String) throws -> String
}

public struct DestProgress: Sendable {
    public enum State: Sendable { case waiting, running, finished, stopped }
    public init() {}
    public var state: State = .waiting
    public var totalFiles = 0
    public var doneFiles = 0
    public var totalBytes: Int64 = 0
    public var doneBytes: Int64 = 0
    public var copied = 0
    public var current = ""
    public var failures: [(file: String, error: String)] = []
    /// Why the destination was skipped or stopped early.
    public var note: String?

    public var fraction: Double {
        totalBytes > 0 ? min(1, Double(doneBytes) / Double(totalBytes)) : (state == .finished ? 1 : 0)
    }
}

/// Thread-safe progress board the UI polls.
public final class ImportProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var dests: [UUID: DestProgress] = [:]
    private var _cancelled = false

    public init() {}

    public func snapshot() -> [UUID: DestProgress] {
        lock.lock(); defer { lock.unlock() }
        return dests
    }

    public func update(_ id: UUID, _ body: (inout DestProgress) -> Void) {
        lock.lock(); defer { lock.unlock() }
        body(&dests[id, default: DestProgress()])
    }

    public func cancel() { lock.lock(); _cancelled = true; lock.unlock() }
    public var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return _cancelled }
}

public enum Engine {
    /// Runs every destination plan, destinations in parallel, a few files at a time each.
    /// Blocks until done. The card is only ever read (apart from the ledger).
    public static func run(
        card root: URL, plans: [DestinationPlan], ledger: Ledger,
        photos: PhotosImporting?, progress: ImportProgress, workersPerFolder: Int = 3
    ) {
        for p in plans {
            progress.update(p.dest.id) {
                $0.totalFiles = p.todo.count
                $0.totalBytes = p.todoBytes
            }
        }
        let group = DispatchGroup()
        for plan in plans {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                runDestination(root: root, plan: plan, ledger: ledger, photos: photos, progress: progress, workers: workersPerFolder)
                group.leave()
            }
        }
        group.wait()
    }

    static func runDestination(
        root: URL, plan: DestinationPlan, ledger: Ledger, photos: PhotosImporting?,
        progress: ImportProgress, workers: Int
    ) {
        let dest = plan.dest
        let id = dest.id
        func stop(_ note: String) { progress.update(id) { $0.state = .stopped; $0.note = note } }

        // Remember files we found already sitting in the destination (if it's the right one).
        do {
            let found = plan.expectedHere == nil ? plan.foundPresent : []
            try ledger.recordAll(found.map { ($0.file, DeliveryStatus.present, $0.ref) }, dest: id)
        } catch {
            return stop(error.localizedDescription)
        }
        if let why = plan.unavailable { return stop(why) }
        if dest.type == .photos && photos == nil && !plan.todo.isEmpty { return stop("Apple Photos isn't available") }

        progress.update(id) { $0.state = .running }
        if dest.type == .folder {
            removeStalePartials(in: Set(plan.todo.map { (dest.folderPath as NSString).appendingPathComponent($0.relDir) }))
        }
        let finalizeLock = NSLock()
        let next = Counter()
        let consecutiveFailures = Counter()
        let abort = Flag()
        let items = plan.todo
        let workerCount = dest.type == .photos ? 1 : max(1, workers)

        DispatchQueue.concurrentPerform(iterations: workerCount) { _ in
            while true {
                if progress.isCancelled || abort.isSet { return }
                let i = next.increment() - 1
                guard i < items.count else { return }
                let file = items[i].file
                progress.update(id) { $0.current = file.name }
                var reported: Int64 = 0
                do {
                    let srcURL = root.appendingPathComponent(file.relPath)
                    var didCopy = true
                    switch dest.type {
                    case .folder:
                        // If the destination's volume went away mid-run, don't recreate its path elsewhere.
                        if let why = Planner.folderUnavailableReason(dest.folderPath) { throw CopyError(message: why) }
                        let dir = (dest.folderPath as NSString).appendingPathComponent(items[i].relDir)
                        let r = try Copier.copy(
                            source: srcURL.path, toDir: dir, name: file.name, size: file.size, mtime: file.mtime,
                            verify: dest.verify, finalizeLock: finalizeLock,
                            progress: { n in reported += n; progress.update(id) { $0.doneBytes += n } },
                            cancelled: { progress.isCancelled || abort.isSet })
                        didCopy = !r.wasPresent
                        try ledger.record(file, dest: id, status: r.wasPresent ? .present : .copied, ref: r.path, sha256: r.sha256)
                    case .photos:
                        precondition(file.kind != .raw, "RAW files never go to Apple Photos")
                        let ref = try photos!.importFile(at: srcURL, kind: file.kind, album: dest.photosAlbum)
                        try ledger.record(file, dest: id, status: .copied, ref: ref)
                    }
                    consecutiveFailures.reset()
                    progress.update(id) {
                        $0.doneFiles += 1
                        if didCopy { $0.copied += 1 }
                        $0.doneBytes += file.size - reported
                    }
                } catch is Cancelled {
                    progress.update(id) { $0.doneBytes -= reported }
                    return
                } catch {
                    progress.update(id) {
                        $0.doneBytes -= reported
                        $0.failures.append((file.relPath, error.localizedDescription))
                    }
                    if consecutiveFailures.increment() >= 8 { abort.set() }
                }
            }
        }

        let wasCancelled = progress.isCancelled // not inside update(): the lock isn't recursive
        progress.update(id) {
            $0.current = ""
            if abort.isSet {
                $0.state = .stopped
                $0.note = "Stopped after repeated errors: \($0.failures.last?.error ?? "")"
            } else if wasCancelled {
                $0.state = .stopped
                $0.note = "Cancelled"
            } else {
                $0.state = .finished
            }
        }
    }

    /// Clears out temporary files left behind by an import that was interrupted (app quit,
    /// power loss). Only touches files named exactly like our own partials,
    /// `.cardamom-<UUID>.partial` — never a photo — and only once nothing has been written
    /// to them for an hour: another computer may be copying into the same folder right now.
    static func removeStalePartials(in dirs: Set<String>) {
        for dir in dirs {
            guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { continue }
            for name in names where name.hasPrefix(".cardamom-") && name.hasSuffix(".partial") {
                let middle = name.dropFirst(".cardamom-".count).dropLast(".partial".count)
                guard UUID(uuidString: String(middle)) != nil else { continue }
                let path = (dir as NSString).appendingPathComponent(name)
                var st = stat()
                guard lstat(path, &st) == 0, time(nil) - st.st_mtimespec.tv_sec > 3600 else { continue }
                unlink(path)
            }
        }
    }

    /// Marks everything a destination still wants as imported, without copying anything.
    public static func markAllDone(plan: DestinationPlan, ledger: Ledger) throws {
        try ledger.recordAll(plan.foundPresent.map { ($0.file, DeliveryStatus.present, $0.ref) }, dest: plan.dest.id)
        try ledger.recordAll(plan.todo.map { ($0.file, DeliveryStatus.marked, "") }, dest: plan.dest.id)
    }
}

final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() -> Int { lock.lock(); defer { lock.unlock() }; n += 1; return n }
    func reset() { lock.lock(); n = 0; lock.unlock() }
}

final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var v = false
    func set() { lock.lock(); v = true; lock.unlock() }
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return v }
}

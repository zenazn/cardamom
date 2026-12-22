import AppKit
import Photos
import CardamomCore
import SwiftUI
import UserNotifications

/// A mounted camera card.
@MainActor
final class Card: ObservableObject, Identifiable {
    let url: URL
    let name: String
    let capacity: Int64
    nonisolated var id: String { url.path }

    @Published var scanning = true
    @Published var files: [CardFile] = []
    @Published var cameraModel: String?
    @Published var sourceID: UUID?
    @Published var error: String?

    @Published var planning = false
    @Published var plans: [DestinationPlan] = []
    /// What other computers still want from this card for themselves.
    @Published var elsewhere: [Elsewhere] = []

    /// The rules the card carries, for setting it up on a Mac that doesn't know it yet.
    @Published var rules: SharedRules?
    /// Other computers that have used this card.
    @Published var otherComputers: [ComputerRecord] = []
    /// Why the card's records can't be used at all (damaged, or from a newer version).
    @Published var problem: String?

    @Published var importing = false
    @Published var progress: [UUID: DestProgress] = [:]
    /// Results of the last finished import, kept so failures stay visible.
    @Published var lastRun: [UUID: DestProgress] = [:]

    /// Recent copy speed per destination, bytes per second (smoothed over ~20 s).
    @Published var rates: [UUID: Double] = [:]
    var samples: [UUID: [(t: Date, bytes: Int64)]] = [:]

    func sampleRates() {
        let now = Date()
        for (id, p) in progress where p.state == .running {
            var s = samples[id, default: []]
            s.append((now, p.doneBytes))
            s.removeAll { now.timeIntervalSince($0.t) > 20 }
            samples[id] = s
            if let first = s.first, now.timeIntervalSince(first.t) >= 2 {
                rates[id] = max(0, Double(p.doneBytes - first.bytes) / now.timeIntervalSince(first.t))
            }
        }
    }

    var ledger: Ledger?
    var photosIndex: PhotosLookup?
    var run: ImportProgress?
    var planGeneration = 0
    var autoImportChecked = false
    /// Drives that were connected, or that we already tried to connect, for this card.
    /// Each gets one automatic attempt, so a drive you eject on purpose stays ejected.
    var volumesHandled: Set<String> = []

    init(url: URL, name: String, capacity: Int64) {
        self.url = url
        self.name = name
        self.capacity = capacity
    }

    func count(_ kinds: FileKind...) -> Int { files.filter { kinds.contains($0.kind) }.count }
    var todoCount: Int { plans.filter { $0.unavailable == nil }.reduce(0) { $0 + $1.todo.count } }
    var todoBytes: Int64 { plans.filter { $0.unavailable == nil }.reduce(0) { $0 + $1.todoBytes } }
}

enum Selection: Hashable {
    case source(UUID)
    case card(String)
}

@MainActor
final class AppModel: ObservableObject {
    @Published var config: Config
    @Published var cards: [Card] = []
    @Published var selection: Selection?
    /// Network drives being connected right now ("/Volumes/photos").
    @Published var connecting: Set<String> = []
    /// Why the last attempt to connect a drive failed.
    @Published var connectErrors: [String: String] = [:]
    /// Addresses that came with a card's rules after it was set up here. Anyone could have
    /// put them there, so they're only used once the user clicks Connect.
    @Published private var offeredServers: [String: String] = [:]
    /// Testing aid: open the preview sheet as soon as a plan is ready.
    var debugShowPreview = false

    /// CARDAMOM_CONFIG points the app at a different config file (used for testing).
    private let store = ConfigStore(url: ProcessInfo.processInfo.environment["CARDAMOM_CONFIG"].map { URL(fileURLWithPath: $0) })
    /// CARDAMOM_CARDS=<folder>[:<folder>…] uses folders as cards and ignores real ones (used for testing).
    private let fakeCards = ProcessInfo.processInfo.environment["CARDAMOM_CARDS"]
        .map { $0.split(separator: ":").map { URL(fileURLWithPath: String($0), isDirectory: true) } }
    /// Serial queue for scanning and planning (keeps card I/O orderly).
    private let work = DispatchQueue(label: "cardamom.work", qos: .userInitiated)
    private var timer: Timer?
    private var replanDebounce: [UUID: DispatchWorkItem] = [:]
    /// Destination drives that were mounted when we last looked.
    private var mountedVolumes: Set<String> = []

    init() {
        config = store.load()
        let nc = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification, NSWorkspace.didRenameVolumeNotification] {
            nc.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshVolumes() }
            }
        }
        refreshVolumes()
        DebugSnapshots.startIfRequested()
        if ProcessInfo.processInfo.environment["CARDAMOM_SHOW_PREVIEW"] != nil { debugShowPreview = true }
        if let first = config.sources.first { selection = .source(first.id) }
    }

    // MARK: Config

    func save() {
        do { try store.save(config) } catch { NSAlert(error: error).runModal() }
    }

    func source(_ id: UUID?) -> Source? { config.sources.first { $0.id == id } }

    func cards(for source: UUID) -> [Card] { cards.filter { $0.sourceID == source } }
    var newCards: [Card] { cards.filter { !$0.scanning && $0.sourceID == nil } }

    func updateSource(_ edited: Source) {
        guard let i = config.sources.firstIndex(where: { $0.id == edited.id }) else { return }
        let old = config.sources[i]
        var source = edited
        source.stampEdits(since: old)
        config.sources[i] = source
        save()
        if old.destinations != source.destinations { learnServers() }
        if old.destinations != source.destinations || old.name != source.name || old.cameraModels != source.cameraModels {
            scheduleSync(source.id)
        }
    }

    func deleteSource(_ id: UUID) {
        config.sources.removeAll { $0.id == id }
        config.cardSources = config.cardSources.filter { $0.value != id }
        save()
        for c in cards where c.sourceID == id {
            c.sourceID = nil
            c.plans = []
            try? c.ledger?.forgetComputer(Computer.current.id) // it no longer wants anything
        }
        selection = config.sources.first.map { .source($0.id) }
    }

    private func scheduleSync(_ sourceID: UUID) {
        replanDebounce[sourceID]?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            for c in self.cards(for: sourceID) { self.syncRules(c) }
        }
        replanDebounce[sourceID] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: item)
    }

    // MARK: Volumes

    func refreshVolumes() {
        let keys: [URLResourceKey] = [.volumeNameKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
                                      .volumeIsInternalKey, .volumeIsLocalKey, .volumeTotalCapacityKey]
        let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        var seen = Set<String>()
        for url in fakeCards ?? [] {
            seen.insert(url.path)
            if cards.contains(where: { $0.id == url.path }) { continue }
            let card = Card(url: url, name: url.lastPathComponent, capacity: 0)
            cards.append(card)
            scan(card)
        }
        for url in vols where fakeCards == nil {
            guard let v = try? url.resourceValues(forKeys: Set(keys)), v.volumeIsLocal == true,
                  v.volumeIsRemovable == true || v.volumeIsEjectable == true || v.volumeIsInternal == false,
                  Scanner.looksLikeCard(url) else { continue }
            seen.insert(url.path)
            if cards.contains(where: { $0.id == url.path }) { continue }
            let card = Card(url: url, name: v.volumeName ?? url.lastPathComponent, capacity: Int64(v.volumeTotalCapacity ?? 0))
            cards.append(card)
            scan(card)
        }
        for gone in cards where !seen.contains(gone.id) {
            gone.run?.cancel()
            if selection == .card(gone.id) { selection = config.sources.first.map { .source($0.id) } }
        }
        cards.removeAll { !seen.contains($0.id) }

        // A destination's drive came or went: check again what can be copied to it.
        let mounted = config.volumes.filter(Volumes.isMounted)
        let changed = mounted.symmetricDifference(mountedVolumes)
        mountedVolumes = mounted
        for v in mounted { connectErrors[v] = nil }
        for card in cards {
            if let s = source(card.sourceID), !s.volumes.isDisjoint(with: changed) { replan(card) }
        }
        learnServers()
    }

    /// Looks at everything afresh: cards, what's on them, the Photos library, and drives
    /// (reconnecting the ones that are missing).
    func refresh() {
        let known = cards.filter { !$0.importing && !$0.scanning }
        connectErrors = [:]
        for card in known { card.volumesHandled = [] }
        refreshVolumes()
        for card in known where cards.contains(where: { $0 === card }) { scan(card, isNew: false) }
    }

    // MARK: Network drives

    /// Remembers the address of every destination drive that is mounted at the moment.
    private func learnServers() {
        let volumes = config.volumes.filter(Volumes.isMounted)
        guard !volumes.isEmpty else { return }
        DispatchQueue.global(qos: .utility).async {
            var found: [String: String] = [:]
            for v in volumes { found[v] = Volumes.serverURL(ofMounted: v)?.absoluteString }
            DispatchQueue.main.async {
                let merged = self.config.servers.merging(found) { $1 }
                guard merged != self.config.servers else { return }
                self.config.servers = merged
                self.save()
                for card in self.cards { self.syncRules(card, thenPlan: false) } // for the other computers
            }
        }
    }

    /// Where a drive can be connected from, if we know.
    func address(of volume: String) -> URL? {
        (config.servers[volume] ?? offeredServers[volume]).flatMap(URL.init(string:))
    }

    /// Connects a network drive we've seen before. Unless `interactive`, it's done silently.
    func connect(_ volume: String, interactive: Bool) {
        guard !connecting.contains(volume), interactive || config.servers[volume] != nil,
              let url = address(of: volume) else { return }
        connecting.insert(volume)
        connectErrors[volume] = nil
        Volumes.connect(to: url, interactive: interactive) { result in
            DispatchQueue.main.async {
                self.connecting.remove(volume)
                self.refreshVolumes() // plans again if the drive is there now
                if !Volumes.isMounted(volume) {
                    switch result {
                    case .connected:
                        self.connectErrors[volume] = "Connected, but not as “\((volume as NSString).lastPathComponent)”. Is another drive using that name?"
                    case .failed(let why): self.connectErrors[volume] = why
                    case .cancelled: break
                    }
                }
                for card in self.cards { self.autoImportIfReady(card) }
            }
        }
    }

    /// Tries, once per card, to connect the drives its files are waiting for.
    private func connectMissingVolumes(for card: Card) {
        let volumes = Set(card.plans.compactMap { Volumes.root(of: $0.dest.folderPath) })
        let missing = Set(card.plans.filter { !$0.todo.isEmpty || $0.dest.restoreMissing }.compactMap(\.missingVolume))
        let new = missing.subtracting(card.volumesHandled)
        card.volumesHandled.formUnion(volumes)
        for v in new { connect(v, interactive: false) }
    }

    // MARK: Scanning

    private func scan(_ card: Card, isNew: Bool = true) {
        let url = card.url
        card.scanning = true
        work.async {
            let files = Scanner.scan(card: url)
            let model = Scanner.cameraModel(card: url, files: files)
            var ledger: Ledger?
            var state: CardState?
            var problem: String?
            if Ledger.exists(onCard: url) {
                do {
                    let l = try Ledger(card: url, create: false)
                    state = try l.state()
                    ledger = l
                } catch { problem = error.localizedDescription }
            }
            DispatchQueue.main.async { [ledger, state, problem] in
                card.files = files
                card.cameraModel = model
                card.ledger = ledger ?? (problem == nil ? card.ledger : nil)
                card.problem = problem
                card.rules = state?.rules
                card.otherComputers = state?.computers.filter { $0.id != Computer.current.id } ?? []
                card.photosIndex = nil
                card.scanning = false
                if problem != nil {
                    card.sourceID = nil
                    card.plans = []
                } else if let state, let sid = self.knownSource(for: state) {
                    card.sourceID = sid
                    self.syncRules(card)
                } else if state?.rules == nil, let model {
                    // A card formatted in camera loses its ledger; recognise it by camera model.
                    let matches = self.config.sources.filter { $0.cameraModels.contains(model) }
                    if matches.count == 1 { self.attach(card, to: matches[0].id) }
                }
                if card.sourceID != nil {
                    if self.selection == nil || (isNew && self.cards.count == 1) { self.selection = .source(card.sourceID!) }
                } else if isNew {
                    self.selection = .card(card.id)
                } else {
                    self.objectWillChange.send() // back into the sidebar's list of new cards
                }
            }
        }
    }

    /// The source this Mac uses for a card.
    private func knownSource(for state: CardState) -> UUID? {
        [config.cardSources[state.cardID], state.sourceID, state.rules?.source].compactMap { $0 }.first { source($0) != nil }
    }

    /// Ties a card to a source. A card that other computers also use keeps the setup they
    /// share; then only this Mac treats it differently.
    func attach(_ card: Card, to sourceID: UUID) {
        do {
            let ledger = try card.ledger ?? Ledger(card: card.url, create: true)
            if ledger.sourceID != sourceID, card.otherComputers.isEmpty {
                try ledger.setMeta("source_id", sourceID.uuidString)
            }
            config.cardSources[ledger.cardID] = ledger.sourceID == sourceID ? nil : sourceID
            save()
            card.ledger = ledger
            card.sourceID = sourceID
            card.error = nil
            if let model = card.cameraModel, var s = source(sourceID), !s.cameraModels.contains(model) {
                s.cameraModels.append(model)
                updateSource(s)
            }
            selection = .source(sourceID)
            syncRules(card)
        } catch {
            card.error = "Couldn't write to this card (is it locked?): \(error.localizedDescription)"
        }
    }

    /// Sets up a card on this Mac with the rules it brought along from another computer.
    func useRules(of card: Card) {
        guard let rules = card.rules, let ledger = card.ledger else { return }
        if source(rules.source) == nil { config.sources.append(Source(rules)) }
        // The user has just seen and accepted these.
        config.servers.merge(rules.servers) { mine, _ in mine }
        config.cardSources[ledger.cardID] = nil
        save()
        attach(card, to: rules.source)
        learnServers()
    }

    /// Brings this Mac's rules and the card's copy up to date with each other.
    private func syncRules(_ card: Card, thenPlan: Bool = true) {
        guard let ledger = card.ledger, let id = card.sourceID else { return }
        if thenPlan, !card.importing { card.planning = true }
        work.async {
            let state = Result { try ledger.state() }
            DispatchQueue.main.async {
                guard card.ledger === ledger, card.sourceID == id, let i = self.config.sources.firstIndex(where: { $0.id == id }) else {
                    if thenPlan { card.planning = false }
                    return
                }
                switch state {
                case .failure(let error):
                    card.error = "Couldn't read the rules on this card: \(error.localizedDescription)"
                case .success(var state):
                    // An older version of Cardamom on another Mac may have claimed the card.
                    let reclaim = state.rules?.source == id && state.sourceID != id
                    if reclaim { state.sourceID = id }
                    let old = self.config.sources[i]
                    var source = old
                    source.update(from: state)
                    if source != old {
                        self.config.sources[i] = source
                        self.save()
                        self.learnServers()
                        if self.cards(for: id).count > 1 { self.scheduleSync(id) } // pass it on
                    }
                    if state.sourceID == id, let rules = state.rules {
                        self.offeredServers.merge(rules.servers) { $1 }
                    }
                    let servers = self.config.servers
                    self.work.async { [state] in
                        do {
                            if reclaim { try ledger.setMeta("source_id", id.uuidString) }
                            try ledger.save(source, servers: servers, over: state)
                        } catch {
                            DispatchQueue.main.async { card.error = "Couldn't save your rules to this card (is it locked?): \(error.localizedDescription)" }
                        }
                    }
                    if state.sourceID == id { card.rules = SharedRules(source, servers: servers) }
                }
                if thenPlan { self.replan(card) }
            }
        }
    }

    /// The user says a shared destination is the right place on this Mac after all.
    func confirm(_ dest: UUID) {
        config.confirmed.insert(dest)
        save()
        for c in cards { replan(c) }
    }

    /// Stops showing what another computer still wants from this card.
    func forgetComputer(_ id: String, on card: Card) {
        do { try card.ledger?.forgetComputer(id) } catch { card.error = error.localizedDescription }
        card.otherComputers.removeAll { $0.id == id }
        replan(card)
    }

    func createSource(named name: String, for card: Card?) {
        let s = Source(name: name.isEmpty ? "New Source" : name)
        config.sources.append(s)
        save()
        if let card { attach(card, to: s.id) } else { selection = .source(s.id) }
    }

    func eject(_ card: Card) {
        card.ledger = nil // closes the database before unmounting
        let url = card.url
        DispatchQueue.global().async {
            do { try NSWorkspace.shared.unmountAndEjectDevice(at: url) } catch {
                DispatchQueue.main.async { card.error = "Couldn't eject: \(error.localizedDescription)" }
            }
        }
    }

    // MARK: Planning

    func replan(_ card: Card) {
        guard let source = source(card.sourceID), !card.importing else { return }
        card.planGeneration += 1
        let gen = card.planGeneration
        card.planning = true
        let files = card.files
        let ledger = card.ledger
        let url = card.url
        let wantsPhotos = source.destinations.contains { $0.enabled && $0.type == .photos }
        let existingIndex = card.photosIndex
        let confirmed = config.confirmed
        work.async {
            var index = existingIndex
            // Ask for Photos access up front (first time only) so the plan and the preview
            // already know which photos are in the library.
            if wantsPhotos, index == nil, PhotosLibrary.requestAccess() {
                index = PhotosPresence.makeLookup(for: files)
            }
            let planner = Planner(card: url, source: source, ledger: ledger, confirmed: confirmed)
            var plans = planner.plan(files: files, photos: index)
            let elsewhere = planner.elsewhere(files: files)
            if PhotosLibrary.isDenied {
                for i in plans.indices where plans[i].dest.type == .photos {
                    plans[i].unavailable = "No access to Photos (allow it in System Settings › Privacy & Security › Photos)"
                }
            }
            DispatchQueue.main.async {
                card.photosIndex = index
                guard gen == card.planGeneration else { return }
                card.plans = plans
                card.elsewhere = elsewhere
                card.planning = false
                self.connectMissingVolumes(for: card)
                self.autoImportIfReady(card)
            }
        }
    }

    /// Starts the automatic import of a newly inserted card, once its plan is ready and any
    /// drive it needs has been connected (or couldn't be).
    private func autoImportIfReady(_ card: Card) {
        guard !card.autoImportChecked, !card.scanning, !card.planning, card.planGeneration > 0,
              !card.plans.contains(where: { $0.missingVolume.map(connecting.contains) ?? false }) else { return }
        card.autoImportChecked = true
        if source(card.sourceID)?.autoImport == true, card.todoCount > 0 { startImport(card) }
    }

    // MARK: Importing

    func startImport(_ card: Card) {
        guard let source = source(card.sourceID), let ledger = card.ledger, !card.importing, !card.planning else { return }
        card.importing = true
        card.error = nil
        card.lastRun = [:]
        let run = ImportProgress()
        card.run = run
        card.progress = [:]
        card.rates = [:]
        card.samples = [:]
        let url = card.url
        let files = card.files
        let confirmed = config.confirmed
        var plans = card.plans
        let needsPhotos = plans.contains { $0.dest.type == .photos && !$0.todo.isEmpty }
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiated, .idleSystemSleepDisabled], reason: "Importing photos")
        startTimer()

        DispatchQueue.global(qos: .userInitiated).async {
            var photos: PhotosLibrary?
            if needsPhotos {
                let hadAccess = PhotosLibrary.isAuthorized
                if PhotosLibrary.requestAccess() {
                    photos = PhotosLibrary()
                    if !hadAccess, let index = PhotosPresence.makeLookup(for: files) {
                        // First time we can see the library: re-plan so photos that are
                        // already in it aren't imported twice.
                        plans = Planner(card: url, source: source, ledger: ledger, confirmed: confirmed).plan(files: files, photos: index)
                        DispatchQueue.main.async { card.photosIndex = index }
                    }
                }
            }
            Engine.run(card: url, plans: plans, ledger: ledger, photos: photos, progress: run)
            let result = run.snapshot()
            DispatchQueue.main.async {
                ProcessInfo.processInfo.endActivity(activity)
                card.importing = false
                card.run = nil
                card.progress = [:]
                card.lastRun = result
                self.finished(card, source: source, result: result, cancelled: run.isCancelled)
            }
        }
    }

    func cancelImport(_ card: Card) { card.run?.cancel() }

    private func finished(_ card: Card, source: Source, result: [UUID: DestProgress], cancelled: Bool) {
        let copied = result.values.reduce(0) { $0 + $1.copied }
        let failed = result.values.reduce(0) { $0 + $1.failures.count }
        let incomplete = result.values.contains { $0.state != .finished }
        if cards.contains(where: { $0 === card }) { replan(card) }
        guard !cancelled else { return }
        notify(title: failed > 0 || incomplete ? "\(source.name): import finished with problems" : "\(source.name): import finished",
               body: failed > 0 ? "\(copied) files imported, \(failed) failed." : "\(copied) files imported from \(card.name).")
        if source.ejectWhenDone, failed == 0, !incomplete { eject(card) }
    }

    func markAllDone(_ card: Card, dest: UUID) {
        guard let ledger = card.ledger, let plan = card.plans.first(where: { $0.dest.id == dest }) else { return }
        do { try Engine.markAllDone(plan: plan, ledger: ledger) } catch { card.error = error.localizedDescription }
        replan(card)
    }

    private func startTimer() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                var any = false
                for c in self.cards where c.importing {
                    any = true
                    if let r = c.run { c.progress = r.snapshot(); c.sampleRates() }
                }
                if !any { self.timer?.invalidate(); self.timer = nil }
            }
        }
    }

    private func notify(title: String, body: String) {
        guard Bundle.main.bundleIdentifier != nil else { return }
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound]) { ok, _ in
            guard ok else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            center.add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
        }
    }
}

/// Testing aid: with CARDAMOM_SNAPSHOT=/some/prefix the app saves a PNG of its own
/// window every second (prefix-0.png, prefix-1.png, …). Off unless the variable is set.
enum DebugSnapshots {
    @MainActor static func startIfRequested() {
        guard let prefix = ProcessInfo.processInfo.environment["CARDAMOM_SNAPSHOT"] else { return }
        var n = 0
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard let main = NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }),
                      let window = Optional(main.attachedSheet ?? main),
                      let view = window.contentView?.superview ?? window.contentView,
                      let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
                view.cacheDisplay(in: view.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(prefix)-\(n).png"))
                n += 1
            }
        }
    }
}

/// "12.4 MB/s · about 14 min left"
func speedAndETA(rate: Double?, remaining: Int64) -> String? {
    guard let rate, rate > 1 else { return nil }
    let speed = "\(formatBytes(Int64(rate)))/s"
    guard remaining > 0 else { return speed }
    let secs = Double(remaining) / rate
    let eta: String
    if secs < 60 { eta = "less than a minute left" }
    else if secs < 3600 { eta = "about \(Int((secs / 60).rounded())) min left" }
    else { eta = "about \(Int(secs / 3600)) h \(Int(secs.truncatingRemainder(dividingBy: 3600) / 60)) min left" }
    return "\(speed) · \(eta)"
}

/// Testing aid: CARDAMOM_PHOTOS_DIAG=<file> makes the app write a read-only report
/// about the Photos database to that file and quit, without showing a window.
enum PhotosDiagnostics {
    static func runIfRequested() {
        guard let out = ProcessInfo.processInfo.environment["CARDAMOM_PHOTOS_DIAG"] else { return }
        var report = ""
        func section(_ title: String, _ sql: String, db: PhotosDatabase) {
            report += "## \(title)\n"
            do { for row in try db.query(sql) { report += row.joined(separator: " | ") + "\n" } }
            catch { report += "ERROR: \(error.localizedDescription)\n" }
            report += "\n"
        }
        do {
            let db = try PhotosDatabase()
            section("tables (import-ish)", "SELECT name FROM sqlite_master WHERE type='table' AND (name LIKE '%IMPORT%' OR name LIKE '%DUPLIC%')", db: db)
            section("ZASSET columns", "SELECT name FROM pragma_table_info('ZASSET') WHERE name LIKE '%TRASH%' OR name LIKE '%FILENAME%' OR name LIKE '%DATE%' OR name LIKE '%IMPORT%' OR name LIKE '%HIDDEN%' OR name LIKE '%KIND%'", db: db)
            section("ZADDITIONALASSETATTRIBUTES columns", "SELECT name FROM pragma_table_info('ZADDITIONALASSETATTRIBUTES') WHERE name LIKE '%ORIGINAL%' OR name LIKE '%IMPORT%' OR name LIKE '%FINGERPRINT%' OR name LIKE '%HASH%' OR name LIKE '%SIZE%'", db: db)
            section("DSC* assets by trashed state", "SELECT a.ZTRASHEDSTATE, count(*), min(x.ZORIGINALFILENAME), max(x.ZORIGINALFILENAME) FROM ZASSET a JOIN ZADDITIONALASSETATTRIBUTES x ON x.ZASSET = a.Z_PK WHERE x.ZORIGINALFILENAME LIKE 'DSC0%' GROUP BY 1", db: db)
            section("trashed DSC* assets", "SELECT x.ZORIGINALFILENAME, x.ZORIGINALFILESIZE FROM ZASSET a JOIN ZADDITIONALASSETATTRIBUTES x ON x.ZASSET = a.Z_PK WHERE x.ZORIGINALFILENAME LIKE 'DSC0%' AND a.ZTRASHEDSTATE != 0 ORDER BY 1 LIMIT 20", db: db)
            section("sample rows", "SELECT x.ZORIGINALFILENAME, x.ZORIGINALFILESIZE, a.ZTRASHEDSTATE, x.ZIMPORTEDBY, x.ZIMPORTSESSIONID, datetime(a.ZDATECREATED + 978307200, 'unixepoch') FROM ZASSET a JOIN ZADDITIONALASSETATTRIBUTES x ON x.ZASSET = a.Z_PK WHERE x.ZORIGINALFILENAME LIKE 'DSC0%' ORDER BY 1 LIMIT 5", db: db)
            section("duplicate DSC* names", "SELECT x.ZORIGINALFILENAME, count(*) FROM ZASSET a JOIN ZADDITIONALASSETATTRIBUTES x ON x.ZASSET = a.Z_PK WHERE x.ZORIGINALFILENAME LIKE 'DSC0%' GROUP BY 1 HAVING count(*) > 1 LIMIT 10", db: db)
        } catch {
            report += "OPEN FAILED: \(error.localizedDescription)\n"
        }
        try? report.write(toFile: out, atomically: true, encoding: .utf8)
        exit(0)
    }
}

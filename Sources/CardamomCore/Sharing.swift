import Foundation

// How several computers share one card.
//
// Every computer keeps its own copy of a source's rules, and every card carries a copy of
// the ones marked "every computer". Whenever a card is inserted the two are merged and
// both sides are updated. Each rule carries the time it was last edited and the latest
// edit wins; deleted rules leave a dated note so that an older copy can't bring them back.
// Merging in any order, any number of times, gives the same result, so it doesn't matter
// which card reaches which computer first.

/// The part of a source that travels on its cards.
public struct SharedRules: Codable, Equatable, Sendable {
    public var source: UUID
    public var name: String
    public var nameModified: Int64
    public var cameraModels: [String]
    public var destinations: [Destination]
    /// Rules that no longer exist (or are no longer shared) → when that happened.
    public var removed: [String: Int64]
    /// Addresses of the network drives the rules use, without user names.
    public var servers: [String: String]

    public init(_ s: Source, servers: [String: String]) {
        source = s.id
        name = s.name
        nameModified = s.nameModified
        cameraModels = s.cameraModels.sorted()
        // Sorted, and without what's private to one computer, so equal rules compare equal.
        destinations = s.destinations.filter { $0.scope == .everyComputer }
            .map { var d = $0; d.enabled = true; return d }
            .sorted { $0.id.uuidString < $1.id.uuidString }
        removed = s.removed
        let volumes = Set(destinations.compactMap(\.volume))
        self.servers = servers.filter { volumes.contains($0.key) }.compactMapValues { address in
            var parts = URLComponents(string: address)
            parts?.user = nil
            parts?.password = nil
            return parts?.string
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        source = try c.decode(UUID.self, forKey: .source)
        name = try c.decode(String.self, forKey: .name)
        nameModified = try c.decodeIfPresent(Int64.self, forKey: .nameModified) ?? 0
        cameraModels = try c.decodeIfPresent([String].self, forKey: .cameraModels) ?? []
        // A rule this version doesn't understand is left alone, not an error: leaving it
        // out here doesn't delete it anywhere, only an entry in `removed` does.
        destinations = try c.decodeIfPresent([Lenient<Destination>].self, forKey: .destinations)?.compactMap(\.value) ?? []
        removed = try c.decodeIfPresent([String: Int64].self, forKey: .removed) ?? [:]
        servers = try c.decodeIfPresent([String: String].self, forKey: .servers) ?? [:]
    }

    private struct Lenient<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }
}

/// What one computer notes on a card about itself, so the others know what it's waiting for.
public struct ComputerRecord: Codable, Equatable, Sendable {
    public struct Rule: Codable, Equatable, Sendable {
        public var id: UUID
        public var name: String
        public var kinds: [FileKind]
    }
    public var id: String
    public var name: String
    /// Seconds since 1970.
    public var lastSeen: Int64
    /// The rules only this computer uses.
    public var rules: [Rule]

    public init(_ computer: Computer, source: Source, now: Date = Date()) {
        id = computer.id
        name = computer.name
        lastSeen = Int64(now.timeIntervalSince1970)
        rules = source.destinations.filter { $0.enabled && $0.scope == .thisMac }.map { d in
            Rule(id: d.id, name: d.name, kinds: FileKind.allCases.filter(d.effectiveKinds.contains))
        }
    }

    /// Worth writing over `old`? (Saves a write to the card for every insertion.)
    func differs(from old: ComputerRecord?) -> Bool {
        guard let old else { return true }
        return name != old.name || rules != old.rules || lastSeen - old.lastSeen > 3600
    }
}

/// Everything on a card that has to do with sharing.
public struct CardState: Sendable {
    public var cardID: String
    public var sourceID: UUID?
    public var rules: SharedRules?
    public var computers: [ComputerRecord]
}

extension Destination {
    /// The later edit wins. Two edits can carry the same time (both dated just after the
    /// version they replaced, on Macs whose clocks are behind); then any fixed order will
    /// do, as long as every computer picks the same one.
    func wins(over other: Destination) -> Bool {
        func contents(_ d: Destination) -> String {
            [d.name, d.type.rawValue, d.kinds.map(\.rawValue).sorted().joined(separator: ","), d.folderPath, d.template,
             d.photosAlbum, "\(d.restoreMissing)", "\(d.verify)"].joined(separator: "\n")
        }
        return (modified, contents(self)) > (other.modified, contents(other))
    }
}

extension Source {
    /// A source set up from the rules found on a card.
    public init(_ r: SharedRules) {
        self.init(name: r.name)
        id = r.source
        merge(r)
        name = r.name
        destinations.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    /// Takes over whatever is newer in `r`.
    public mutating func merge(_ r: SharedRules) {
        if (r.nameModified, r.name) > (nameModified, name) { name = r.name; nameModified = r.nameModified }
        cameraModels += r.cameraModels.filter { !cameraModels.contains($0) }
        removed.merge(r.removed) { max($0, $1) }

        for var new in r.destinations {
            new.scope = .everyComputer
            if let gone = removed[new.id.uuidString], gone >= new.modified { continue }
            if let i = destinations.firstIndex(where: { $0.id == new.id }) {
                guard new.wins(over: destinations[i]) else { continue }
                new.enabled = destinations[i].enabled // each computer's own choice
                destinations[i] = new
            } else {
                destinations.append(new)
            }
        }
        destinations.removeAll { d in
            d.scope == .everyComputer && (removed[d.id.uuidString].map { $0 >= d.modified } ?? false)
        }
    }

    /// Dates the edits that turned `old` into this source, so that they win when merged.
    public mutating func stampEdits(since old: Source, now: Date = Date()) {
        let now = Int64(now.timeIntervalSince1970 * 1000)
        if name != old.name { nameModified = max(now, old.nameModified + 1) }
        for i in destinations.indices {
            let d = destinations[i]
            let before = old.destinations.first { $0.id == d.id }
            if let before, before.isSameRule(as: d) { continue }
            // Later than anything known about this rule, even if this Mac's clock is behind.
            let time = max(now, (before?.modified ?? 0) + 1, (removed[d.id.uuidString] ?? 0) + 1)
            destinations[i].modified = time
            if before?.scope == .everyComputer, d.scope == .thisMac { removed[d.id.uuidString] = time }
        }
        for d in old.destinations where d.scope == .everyComputer && !destinations.contains(where: { $0.id == d.id }) {
            removed[d.id.uuidString] = max(now, d.modified + 1)
        }
    }

    /// Gives rules that belong to this computer alone new identities. The ledger tells
    /// destinations apart by ID, so two computers must never use the same one for
    /// different disks: each would believe the other's copies were its own.
    mutating func reidentifyLocalRules(_ isTaken: (UUID) -> Bool = { _ in true }) {
        for i in destinations.indices where destinations[i].scope == .thisMac && isTaken(destinations[i].id) {
            destinations[i].id = UUID()
        }
    }

    /// Updates this source from what's on one of its cards.
    public mutating func update(from card: CardState, computer: Computer = .current) {
        if card.sourceID == id, let r = card.rules, r.source == id { merge(r) }
        // This Mac's settings were copied from another one, which noted these IDs first.
        let taken = Set(card.computers.filter { $0.id != computer.id }.flatMap(\.rules).map(\.id))
        reidentifyLocalRules(taken.contains)
    }
}

extension Config {
    /// Makes this the configuration of `computer`. Returns whether anything changed.
    mutating func adopt(_ computer: Computer) -> Bool {
        guard self.computer != computer.id else { return false }
        if self.computer != nil {
            // Written on another Mac: copied by hand, or by Migration Assistant.
            for i in sources.indices { sources[i].reidentifyLocalRules() }
            confirmed = []
        }
        self.computer = computer.id
        return true
    }
}

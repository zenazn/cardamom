import Foundation

// MARK: - File kinds

public enum FileKind: String, Codable, CaseIterable, Hashable, Sendable {
    case raw, jpeg, heif, video, other

    public var label: String {
        switch self {
        case .raw: return "RAW"
        case .jpeg: return "JPEG"
        case .heif: return "HEIF"
        case .video: return "Video"
        case .other: return "Other"
        }
    }

    static let rawExts: Set<String> = [
        "arw", "dng", "cr2", "cr3", "crw", "nef", "nrw", "raf", "orf", "rw2", "rwl", "pef",
        "srw", "sr2", "srf", "3fr", "fff", "iiq", "x3f", "erf", "mos", "gpr",
    ]
    static let jpegExts: Set<String> = ["jpg", "jpeg", "jpe"]
    static let heifExts: Set<String> = ["hif", "heic", "heif"]
    static let videoExts: Set<String> = ["mp4", "mov", "mts", "m2ts", "avi", "mxf", "m4v"]

    /// Classify a file by its card-relative path. Stills only count as photos when they
    /// live under DCIM; elsewhere (e.g. Sony's PRIVATE/M4ROOT/THMBNL) they are camera
    /// housekeeping and classified as `.other`.
    public static func classify(relPath: String) -> FileKind {
        let ext = (relPath as NSString).pathExtension.lowercased()
        if videoExts.contains(ext) { return .video }
        let inDCIM = relPath.uppercased().hasPrefix("DCIM/")
        guard inDCIM else { return .other }
        if rawExts.contains(ext) { return .raw }
        if jpegExts.contains(ext) { return .jpeg }
        if heifExts.contains(ext) { return .heif }
        return .other
    }
}

// MARK: - Destinations

public enum DestinationType: String, Codable, Sendable {
    case folder
    case photos
}

public struct Destination: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    public var type: DestinationType
    public var enabled: Bool = true
    public var kinds: Set<FileKind>

    // Folder destinations
    public var folderPath: String = ""
    /// Subfolder pattern below `folderPath`. Tokens: {path} {dcim} {YYYY} {MM} {DD} {kind} {source}
    public var template: String = "{dcim}"
    /// If true, a file that was imported but has since gone missing from the folder is
    /// copied again (mirror semantics). If false, each file is imported exactly once.
    public var restoreMissing: Bool = false
    /// Re-read the copy from the destination and compare checksums.
    public var verify: Bool = false

    // Photos destinations
    public var photosAlbum: String = ""

    public init(name: String, type: DestinationType, kinds: Set<FileKind>) {
        self.name = name
        self.type = type
        self.kinds = kinds
    }

    /// Kinds a destination type may ever receive. RAW files never go into Apple Photos.
    public static func allowedKinds(for type: DestinationType) -> [FileKind] {
        switch type {
        case .folder: return FileKind.allCases
        case .photos: return [.jpeg, .heif, .video]
        }
    }

    public var effectiveKinds: Set<FileKind> {
        kinds.intersection(Destination.allowedKinds(for: type))
    }

    public static let templatePresets: [(label: String, template: String)] = [
        ("Same folders as the card's DCIM", "{dcim}"),
        ("Same folders as the whole card", "{path}"),
        ("By day — 2026/2026-12-20", "{YYYY}/{YYYY}-{MM}-{DD}"),
        ("By month — 2026/12", "{YYYY}/{MM}"),
        ("Everything in one folder", ""),
    ]
}

// MARK: - Sources

/// A source is a camera (or other card-producing thing) with its own import rules.
/// Any number of physical cards can be attached to one source.
public struct Source: Codable, Identifiable, Hashable, Sendable {
    public var id: UUID = UUID()
    public var name: String
    /// EXIF camera models seen on this source's cards; used to re-attach a card
    /// automatically after it was formatted in camera.
    public var cameraModels: [String] = []
    public var destinations: [Destination] = []
    public var autoImport: Bool = false
    public var ejectWhenDone: Bool = false

    public init(name: String) { self.name = name }

    /// Drives that folder destinations are on.
    public var volumes: Set<String> {
        Set(destinations.compactMap { $0.type == .folder ? Volumes.root(of: $0.folderPath) : nil })
    }
}

public struct Config: Codable, Sendable {
    public var sources: [Source] = []
    /// Where each network drive used by a destination is, so it can be reconnected:
    /// "/Volumes/photos" → "smb://me@nas.local/photos". Learned whenever it's mounted.
    public var servers: [String: String] = [:]
    public init() {}

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        sources = try c.decode([Source].self, forKey: .sources)
        // Missing from configs saved by older versions.
        servers = try c.decodeIfPresent([String: String].self, forKey: .servers) ?? [:]
    }

    /// Drives that folder destinations are on.
    public var volumes: Set<String> { Set(sources.flatMap(\.volumes)) }
}

public final class ConfigStore {
    public let url: URL

    public init(url: URL? = nil) {
        if let url { self.url = url } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("Cardamom", isDirectory: true)
            self.url = base.appendingPathComponent("config.json")
        }
    }

    public func load() -> Config {
        guard let data = try? Data(contentsOf: url),
              let cfg = try? JSONDecoder().decode(Config.self, from: data) else { return Config() }
        return cfg
    }

    public func save(_ config: Config) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(config).write(to: url, options: .atomic)
    }
}

// MARK: - Card files

public struct CardFile: Hashable, Sendable {
    public let relPath: String
    public let size: Int64
    /// Modification time, whole seconds since 1970.
    public let mtime: Int64
    public let kind: FileKind

    public var name: String { (relPath as NSString).lastPathComponent }
    public var key: FileKey { FileKey(relPath: relPath, size: size, mtime: mtime) }
}

/// Identity of a file on a card: path + size + mtime. Good enough for a camera that
/// isn't trying to trick us, and cheap to compute for thousands of files.
public struct FileKey: Hashable, Sendable {
    public let relPath: String
    public let size: Int64
    public let mtime: Int64
}

public func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

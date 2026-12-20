import Foundation
import Photos

/// Bridge to Apple Photos. Only ever adds assets; never edits or removes any.
public final class PhotosLibrary: PhotosImporting {
    public init() {}

    public static var isAuthorized: Bool {
        PHPhotoLibrary.authorizationStatus(for: .readWrite) == .authorized
    }

    public static var isDenied: Bool {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        return s == .denied || s == .restricted
    }

    /// Asks for access if needed. Blocks; call off the main thread.
    public static func requestAccess() -> Bool {
        if isAuthorized { return true }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        PHPhotoLibrary.requestAuthorization(for: .readWrite) { status in
            ok = status == .authorized
            sem.signal()
        }
        sem.wait()
        return ok
    }

    private var albumCache: [String: PHAssetCollection] = [:]
    private let lock = NSLock()

    private func album(named title: String) throws -> PHAssetCollection {
        lock.lock(); defer { lock.unlock() }
        if let a = albumCache[title] { return a }
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "title = %@", title)
        if let a = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumRegular, options: opts).firstObject {
            albumCache[title] = a
            return a
        }
        var placeholderID = ""
        try PHPhotoLibrary.shared().performChangesAndWait {
            placeholderID = PHAssetCollectionChangeRequest.creationRequestForAssetCollection(withTitle: title)
                .placeholderForCreatedAssetCollection.localIdentifier
        }
        guard let a = PHAssetCollection.fetchAssetCollections(withLocalIdentifiers: [placeholderID], options: nil).firstObject else {
            throw CopyError(message: "Couldn't create the album “\(title)” in Photos")
        }
        albumCache[title] = a
        return a
    }

    public func importFile(at url: URL, kind: FileKind, album: String) throws -> String {
        precondition(kind != .raw, "RAW files never go to Apple Photos")
        let collection = album.isEmpty ? nil : try self.album(named: album)
        var localID = ""
        try PHPhotoLibrary.shared().performChangesAndWait {
            let req = PHAssetCreationRequest.forAsset()
            let opts = PHAssetResourceCreationOptions()
            opts.shouldMoveFile = false // Photos copies; the card is left untouched
            opts.originalFilename = url.lastPathComponent
            req.addResource(with: kind == .video ? .video : .photo, fileURL: url, options: opts)
            if let placeholder = req.placeholderForCreatedAsset {
                localID = placeholder.localIdentifier
                if let collection {
                    PHAssetCollectionChangeRequest(for: collection)?.addAssets([placeholder] as NSArray)
                }
            }
        }
        return localID
    }
}

/// Snapshot of original file names in the Photos library within a date range, used to
/// avoid importing a photo that is already there (e.g. imported by hand earlier).
public final class PhotosIndex: PhotosLookup {
    private var byName: [String: [Date]] = [:]
    static let window: TimeInterval = 48 * 3600

    /// Builds the index for assets created between `from` and `to` (padded by the match window).
    public init(from: Date, to: Date) {
        let opts = PHFetchOptions()
        opts.predicate = NSPredicate(format: "creationDate >= %@ AND creationDate <= %@",
                                     from.addingTimeInterval(-PhotosIndex.window) as NSDate,
                                     to.addingTimeInterval(PhotosIndex.window) as NSDate)
        opts.includeHiddenAssets = true
        PHAsset.fetchAssets(with: opts).enumerateObjects { asset, _, _ in
            guard let date = asset.creationDate else { return }
            for r in PHAssetResource.assetResources(for: asset) {
                self.byName[r.originalFilename.uppercased(), default: []].append(date)
            }
        }
    }

    public var count: Int { byName.count }

    public func contains(_ file: CardFile) -> Bool {
        guard let dates = byName[file.name.uppercased()] else { return false }
        let date = Date(timeIntervalSince1970: TimeInterval(file.mtime))
        return dates.contains { abs($0.timeIntervalSince(date)) <= PhotosIndex.window }
    }
}

/// The preferred "already in Photos?" check: original file name + exact original file
/// size, read straight from the library's catalogue. Unlike PhotoKit this also sees
/// photos sitting in Recently Deleted, which matches what Photos' own import screen
/// treats as already imported. Read-only; falls back to `PhotosIndex` if the
/// (undocumented) database can't be read.
public final class PhotosCatalogIndex: PhotosLookup {
    private var seen = Set<String>()

    public init() throws {
        let db = try PhotosDatabase()
        let rows = try db.query("""
            SELECT upper(ZORIGINALFILENAME), ZORIGINALFILESIZE FROM ZADDITIONALASSETATTRIBUTES
            WHERE ZORIGINALFILENAME IS NOT NULL AND ZORIGINALFILESIZE > 0
            """)
        for r in rows { seen.insert("\(r[0])|\(r[1])") }
        guard !seen.isEmpty else { throw LedgerError(message: "Photos database had no usable rows") }
    }

    public var count: Int { seen.count }

    public func contains(_ file: CardFile) -> Bool {
        seen.contains("\(file.name.uppercased())|\(file.size)")
    }
}

public enum PhotosPresence {
    /// Builds the best available lookup. Requires Photos access to have been granted.
    public static func makeLookup(for files: [CardFile]) -> PhotosLookup? {
        if let catalog = try? PhotosCatalogIndex() { return catalog }
        guard let lo = files.map(\.mtime).min(), let hi = files.map(\.mtime).max() else { return nil }
        return PhotosIndex(from: Date(timeIntervalSince1970: TimeInterval(lo)), to: Date(timeIntervalSince1970: TimeInterval(hi)))
    }
}

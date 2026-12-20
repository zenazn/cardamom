import Foundation
import ImageIO

public enum Scanner {
    /// Lists every regular file on the card (read-only walk). Hidden files and folders
    /// (including our own `.cardamom`) and system folders are skipped.
    public static func scan(card root: URL) -> [CardFile] {
        var out: [CardFile] = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .isDirectoryKey, .fileSizeKey, .contentModificationDateKey]
        guard let en = FileManager.default.enumerator(
            at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) else { return [] }
        let rootPath = root.standardizedFileURL.path
        for case let url as URL in en {
            guard let v = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            if v.isDirectory == true {
                if url.lastPathComponent == "System Volume Information" { en.skipDescendants() }
                continue
            }
            guard v.isRegularFile == true, let size = v.fileSize, let m = v.contentModificationDate else { continue }
            var rel = url.standardizedFileURL.path
            guard rel.hasPrefix(rootPath) else { continue }
            rel.removeFirst(rootPath.count)
            while rel.hasPrefix("/") { rel.removeFirst() }
            out.append(CardFile(relPath: rel, size: Int64(size), mtime: Int64(m.timeIntervalSince1970.rounded(.down)),
                                kind: FileKind.classify(relPath: rel)))
        }
        out.sort { $0.relPath.localizedStandardCompare($1.relPath) == .orderedAscending }
        return out
    }

    /// True when the volume looks like a camera card.
    public static func looksLikeCard(_ root: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: root.appendingPathComponent("DCIM").path, isDirectory: &isDir) && isDir.boolValue
    }

    /// EXIF camera model of the first readable still on the card, e.g. "ILCE-7CR".
    public static func cameraModel(card root: URL, files: [CardFile]) -> String? {
        for f in files where f.kind == .jpeg || f.kind == .heif || f.kind == .raw {
            let url = root.appendingPathComponent(f.relPath)
            guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
                  let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
                  let model = tiff[kCGImagePropertyTIFFModel] as? String else { continue }
            return model.trimmingCharacters(in: .whitespaces)
        }
        return nil
    }
}

public struct DateParts: Sendable {
    public let year: Int, month: Int, day: Int
    public init(year: Int, month: Int, day: Int) { self.year = year; self.month = month; self.day = day }
}

public enum CaptureDate {
    /// Capture date in camera-local time: EXIF DateTimeOriginal when readable, else the
    /// file's modification time in the Mac's time zone.
    public static func parts(card root: URL, file: CardFile) -> DateParts {
        if file.kind != .video && file.kind != .other,
           let src = CGImageSourceCreateWithURL(root.appendingPathComponent(file.relPath) as CFURL, nil),
           let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
           let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any],
           let s = exif[kCGImagePropertyExifDateTimeOriginal] as? String,
           let p = parseExif(s) {
            return p
        }
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date(timeIntervalSince1970: TimeInterval(file.mtime)))
        return DateParts(year: c.year ?? 1970, month: c.month ?? 1, day: c.day ?? 1)
    }

    /// "2026:12:18 07:46:01" → parts
    static func parseExif(_ s: String) -> DateParts? {
        let nums = s.prefix(10).split(separator: ":").compactMap { Int($0) }
        guard nums.count == 3, nums[0] > 1900, (1...12).contains(nums[1]), (1...31).contains(nums[2]) else { return nil }
        return DateParts(year: nums[0], month: nums[1], day: nums[2])
    }
}

public enum Template {
    public static func needsDate(_ t: String) -> Bool {
        t.contains("{YYYY}") || t.contains("{YY}") || t.contains("{MM}") || t.contains("{DD}")
    }

    /// Expands a subfolder pattern to a relative directory ("" means the destination root).
    public static func expand(_ template: String, file: CardFile, sourceName: String, date: DateParts?) -> String {
        let dir = (file.relPath as NSString).deletingLastPathComponent
        var dcim = dir
        if dir.uppercased() == "DCIM" { dcim = "" } else if dir.uppercased().hasPrefix("DCIM/") { dcim = String(dir.dropFirst(5)) }
        var s = template
        s = s.replacingOccurrences(of: "{path}", with: dir)
        s = s.replacingOccurrences(of: "{dcim}", with: dcim)
        s = s.replacingOccurrences(of: "{kind}", with: file.kind.label)
        s = s.replacingOccurrences(of: "{source}", with: sourceName)
        if let d = date {
            s = s.replacingOccurrences(of: "{YYYY}", with: String(format: "%04d", d.year))
            s = s.replacingOccurrences(of: "{YY}", with: String(format: "%02d", d.year % 100))
            s = s.replacingOccurrences(of: "{MM}", with: String(format: "%02d", d.month))
            s = s.replacingOccurrences(of: "{DD}", with: String(format: "%02d", d.day))
        }
        // Normalise: no empty, "." or ".." components, no ":" (Finder's separator).
        let comps = s.split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ":", with: "-") }
            .filter { !$0.isEmpty && $0 != "." && $0 != ".." }
        return comps.joined(separator: "/")
    }
}

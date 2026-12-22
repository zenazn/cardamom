import Foundation
import NetFS

/// Drives under /Volumes, and reconnecting the network ones when they aren't mounted.
public enum Volumes {
    /// "/Volumes/photos/sony" → "/Volumes/photos". Nil for folders on the startup disk.
    public static func root(of path: String) -> String? {
        let parts = path.split(separator: "/")
        guard path.hasPrefix("/Volumes/"), parts.count >= 2 else { return nil }
        return "/Volumes/\(parts[1])"
    }

    /// Reads the system's mount table. Never touches the drive itself, so it can't hang
    /// on a server that has gone away.
    public static func isMounted(_ root: String) -> Bool {
        let flags = MNT_NOWAIT
        let count = getfsstat(nil, 0, flags)
        guard count > 0 else { return false }
        // A little room to spare in case something is mounted between the two calls.
        var table = Array(repeating: Darwin.statfs(), count: Int(count) + 8)
        let n = getfsstat(&table, Int32(MemoryLayout<Darwin.statfs>.stride * table.count), flags)
        guard n > 0 else { return false }
        return table.prefix(Int(n)).contains { entry in
            withUnsafeBytes(of: entry.f_mntonname) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) } == root
        }
    }

    /// The address a mounted network drive came from, e.g. "smb://me@nas.local/photos".
    /// Never includes a password. Nil for local drives. May block; call off the main thread.
    public static func serverURL(ofMounted root: String) -> URL? {
        let keys: Set<URLResourceKey> = [.volumeIsLocalKey, .volumeURLForRemountingKey]
        guard isMounted(root),
              let v = try? URL(fileURLWithPath: root, isDirectory: true).resourceValues(forKeys: keys),
              v.volumeIsLocal == false, let url = v.volumeURLForRemounting,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        parts.password = nil
        return parts.url
    }

    public enum ConnectResult: Sendable {
        case connected
        case cancelled
        case failed(String)
    }

    /// Mounts a network drive the way Finder does, with the login saved in the keychain.
    /// With `interactive`, macOS may ask for a name and password (or explain what's wrong);
    /// otherwise nothing is ever shown. Calls back on a background queue.
    public static func connect(to url: URL, interactive: Bool, timeout: TimeInterval = 20,
                               completion: @escaping @Sendable (ConnectResult) -> Void) {
        let host = url.host?.components(separatedBy: "._").first ?? "The server"
        // Always try quietly first: an unreachable server keeps macOS busy for over a
        // minute, so we give up on it ourselves. Only a server that answered gets to show a
        // dialog, and then there's no time limit, since someone may be typing a password.
        mount(url, allowUI: false, timeout: timeout) { status in
            switch status {
            case nil:
                completion(.failed("\(host) didn't answer. Is it on, and on the same network?"))
            case 0, EEXIST: // EEXIST: already mounted
                completion(.connected)
            case ENOENT:
                completion(.failed("\(host) has no shared folder named “\(url.lastPathComponent)”."))
            case let status? where !interactive:
                completion(.failed("Couldn't connect to \(host): \(describe(status))."))
            default:
                mount(url, allowUI: true, timeout: nil) { status in
                    switch status {
                    case 0, EEXIST: completion(.connected)
                    case ECANCELED, -128: completion(.cancelled) // -128: userCanceledErr
                    default: completion(.failed("Couldn't connect to \(host): \(describe(status ?? ETIMEDOUT))."))
                    }
                }
            }
        }
    }

    private static func describe(_ status: Int32) -> String {
        status > 0 ? String(cString: strerror(status)) : "error \(status)"
    }

    /// Calls back exactly once with NetFS's status, or nil if `timeout` ran out first.
    private static func mount(_ url: URL, allowUI: Bool, timeout: TimeInterval?,
                              completion: @escaping @Sendable (Int32?) -> Void) {
        // Everything below runs on this serial queue, so the callback and the timeout
        // can't both win.
        let queue = DispatchQueue(label: "cardamom.connect")
        queue.async {
            let finished = Flag()
            let options = NSMutableDictionary()
            options[kNAUIOptionKey as String] = (allowUI ? kNAUIOptionAllowUI : kNAUIOptionNoUI) as String
            var request: AsyncRequestID?
            let rc = NetFSMountURLAsync(url as CFURL, nil, nil, nil, options, nil, &request, queue) { status, _, _ in
                guard !finished.isSet else { return }
                finished.set()
                completion(status)
            }
            guard rc == 0 else {
                finished.set()
                return completion(rc)
            }
            guard let timeout else { return }
            let pending = request
            queue.asyncAfter(deadline: .now() + timeout) {
                guard !finished.isSet else { return }
                finished.set()
                _ = NetFSMountURLCancel(pending)
                completion(nil)
            }
        }
    }
}

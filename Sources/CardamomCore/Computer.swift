import CryptoKit
import Foundation
import IOKit
import SystemConfiguration

/// The computer (and user account) Cardamom is running on, as recorded on cards.
public struct Computer: Sendable, Equatable {
    /// Stays the same across reinstalls, and differs between Macs even when their settings
    /// were copied from one to the other. A hash, so no hardware ID ends up on a card.
    public let id: String
    /// "Alex's MacBook Pro"
    public let name: String

    public init(id: String, name: String) { self.id = id; self.name = name }

    /// CARDAMOM_COMPUTER=<name> pretends to be another computer (used for testing).
    public static let current: Computer = {
        if let fake = ProcessInfo.processInfo.environment["CARDAMOM_COMPUTER"], !fake.isEmpty {
            return Computer(id: "test-\(fake)", name: fake)
        }
        let name = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "Mac"
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        let hardware = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? String
        let digest = SHA256.hash(data: Data("cardamom/\(hardware ?? name)/\(NSUserName())".utf8))
        return Computer(id: digest.prefix(8).map { String(format: "%02x", $0) }.joined(), name: name)
    }()
}

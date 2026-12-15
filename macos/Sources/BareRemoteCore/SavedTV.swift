import Darwin
import Foundation
import Security

/// A TV this installation paired earlier. Only its exact DER certificate is trusted.
public struct KnownTV: Codable, Equatable, Sendable {
    public var host: String
    public var name: String
    public var certificate: Data

    public init(host: String, name: String, certificate: Data) {
        self.host = host
        self.name = name
        self.certificate = certificate
    }
}

/// The current locally paired TV, plus a bounded list of TVs paired earlier
/// (home after a hotel, for example). Every certificate is an exact DER pin.
/// The whole value is one file, so host, pin and list are committed together.
public struct SavedTV: Codable, Equatable, Sendable {
    public static let maximumPrevious = 4

    public var host: String
    public var name: String
    public var certificate: Data
    /// Earlier TVs, most recent first. Never contains the current certificate.
    public var previous: [KnownTV]

    public init(host: String, name: String, certificate: Data, previous: [KnownTV] = []) {
        self.host = host
        self.name = name
        self.certificate = certificate
        self.previous = previous
    }

    private enum CodingKeys: String, CodingKey { case host, name, certificate, previous }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        host = try container.decode(String.self, forKey: .host)
        name = try container.decode(String.self, forKey: .name)
        certificate = try container.decode(Data.self, forKey: .certificate)
        // Files written before the list existed have no earlier TVs.
        previous = try container.decodeIfPresent([KnownTV].self, forKey: .previous) ?? []
    }

    /// The remembered list once `next` becomes the current pin. The current TV
    /// is kept; only entries beyond the bounded list are ever dropped.
    public func retiring(to next: Data) -> [KnownTV] {
        var result: [KnownTV] = []
        if certificate != next { result.append(KnownTV(host: host, name: name, certificate: certificate)) }
        for tv in previous where result.count < Self.maximumPrevious {
            if tv.certificate == next || result.contains(where: { $0.certificate == tv.certificate }) { continue }
            result.append(tv)
        }
        return result
    }

    /// A newly paired TV becomes current and this one is remembered.
    public func pairing(host: String, name: String, certificate: Data) -> SavedTV {
        SavedTV(host: host, name: name, certificate: certificate, previous: retiring(to: certificate))
    }

    /// An earlier TV becomes current at `host` after a ready pinned connection
    /// proved its exact certificate. This TV is remembered in its place.
    public func adopting(previous index: Int, at host: String) -> SavedTV {
        let known = previous[index]
        return SavedTV(host: host, name: known.name, certificate: known.certificate,
                       previous: retiring(to: known.certificate))
    }

    /// Loads the saved pairing, or nil when none exists. Invalid storage fails
    /// closed instead of silently discarding the pin and initiating pairing.
    public static func load(from url: URL? = nil) throws -> SavedTV? {
        let location = try url ?? storageURL()
        let manager = FileManager.default
        guard manager.fileExists(atPath: location.path) else { return nil }
        let attributes = try manager.attributesOfItem(atPath: location.path)
        guard let size = attributes[.size] as? NSNumber, size.intValue <= 128 * 1024 else {
            throw StorageError.invalidFile
        }
        let saved = try JSONDecoder().decode(SavedTV.self, from: Data(contentsOf: location))
        try saved.validate()
        return saved
    }

    /// Atomically replaces the saved pairing only after validating all fields.
    public func save(to url: URL? = nil) throws {
        try validate()
        let location = try url ?? Self.storageURL()
        let manager = FileManager.default
        try manager.createDirectory(at: location.deletingLastPathComponent(),
                                    withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let data = try JSONEncoder().encode(self)
        let temporary = location.deletingLastPathComponent()
            .appendingPathComponent(".tv-\(UUID().uuidString).tmp")
        defer { try? manager.removeItem(at: temporary) }
        try data.write(to: temporary, options: .withoutOverwriting)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        // Configure the complete replacement before the atomic rename. There
        // must be no fallible step after committing a changed saved address.
        let status = temporary.withUnsafeFileSystemRepresentation { source in
            location.withUnsafeFileSystemRepresentation { destination in
                Darwin.rename(source!, destination!)
            }
        }
        guard status == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    }

    /// Removes the saved TV and every earlier TV. The Keychain identity remains.
    public static func forget(at url: URL? = nil) throws {
        let location = try url ?? storageURL()
        do {
            try FileManager.default.removeItem(at: location)
        } catch CocoaError.fileNoSuchFile {
            // Forget is idempotent.
        }
    }

    private static func storageURL() throws -> URL {
        try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                    appropriateFor: nil, create: false)
            .appendingPathComponent("BareRemote", isDirectory: true)
            .appendingPathComponent("tv.json", isDirectory: false)
    }

    private func validate() throws {
        try Self.validate(host: host, name: name, certificate: certificate)
        guard previous.count <= Self.maximumPrevious else { throw StorageError.invalidFile }
        var pins: Set<Data> = [certificate]
        for tv in previous {
            try Self.validate(host: tv.host, name: tv.name, certificate: tv.certificate)
            guard pins.insert(tv.certificate).inserted else { throw StorageError.invalidFile }
        }
    }

    private static func validate(host: String, name: String, certificate: Data) throws {
        var address = in_addr()
        guard host.utf8.count <= 15, host.withCString({ inet_pton(AF_INET, $0, &address) }) == 1 else {
            throw StorageError.invalidHost
        }
        let components = host.split(separator: ".", omittingEmptySubsequences: false)
        guard components.count == 4, components.allSatisfy({ component in
            guard let number = UInt8(component) else { return false }
            return String(number) == component
        }) else { throw StorageError.invalidHost }
        guard name.utf8.count <= 256, !name.contains(where: { $0.isNewline || $0.asciiValue.map { $0 < 32 } == true }) else {
            throw StorageError.invalidName
        }
        guard !certificate.isEmpty, certificate.count <= 64 * 1024,
              SecCertificateCreateWithData(nil, certificate as CFData) != nil else {
            throw StorageError.invalidCertificate
        }
    }

    public enum StorageError: LocalizedError {
        case invalidFile, invalidHost, invalidName, invalidCertificate

        public var errorDescription: String? {
            switch self {
            case .invalidFile: return "The saved TV file is invalid."
            case .invalidHost: return "Enter the TV's numeric IPv4 address."
            case .invalidName: return "The TV name is invalid."
            case .invalidCertificate: return "The saved TV certificate is invalid. Pair with a TV code again."
            }
        }
    }
}

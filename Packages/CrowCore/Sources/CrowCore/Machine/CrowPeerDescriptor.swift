import Foundation

/// What crowd tells anyone who asks who it is (ADR 0055): the body of
/// `GET /.well-known/crow/machine`, served with no sign-in while the
/// `machines.tailnet` trial flag is on.
///
/// It is public, so it holds only what another Crow needs to recognise this
/// one. Nothing about sessions, workspaces, repos or the operator goes here.
///
/// A reader treats every field as a claim by whoever answered, not as proof.
/// See `TailnetPeerService.verifiedAddress(of:on:)` for the check that comes
/// before a credential is sent.
public struct CrowPeerDescriptor: Codable, Sendable, Equatable {
    /// Where crowd serves it.
    public static let path = "/.well-known/crow/machine"
    /// The shape of this object. Adding a field doesn't change it: readers
    /// ignore what they don't know. A change a version 1 reader would misread
    /// gets a new path instead.
    public static let currentVersion = 1
    /// What this crowd speaks to another crowd. 1: this descriptor, nothing
    /// more. Raised when machines start to talk to each other in a way an
    /// older crowd can't answer.
    public static let currentProtocol = 1
    /// A longer answer isn't a descriptor.
    public static let maxBytes = 4096
    static let maxBuildLength = 100

    public var version: Int
    /// The asked machine's id (`machine.json`), a UUID.
    public var machineID: String
    public var label: String
    /// The `X-Crow-Version` value: `<version>+<short sha>`.
    public var build: String
    public var protocolVersion: Int

    public init(
        version: Int = CrowPeerDescriptor.currentVersion, machineID: String, label: String, build: String,
        protocolVersion: Int = CrowPeerDescriptor.currentProtocol
    ) {
        self.version = version
        self.machineID = machineID
        self.label = label
        self.build = build
        self.protocolVersion = protocolVersion
    }

    enum CodingKeys: String, CodingKey {
        case version
        case machineID = "machine_id"
        case label, build
        case protocolVersion = "protocol"
    }

    /// The descriptor in a stranger's answer, or nil when it isn't one: too
    /// long, not this shape, an id that isn't a UUID, or a label or build crowd
    /// would never send. The id comes back in one spelling (upper case).
    public static func parse(_ data: Data) -> CrowPeerDescriptor? {
        guard data.count <= maxBytes, var found = try? JSONDecoder().decode(Self.self, from: data),
              found.version >= 1, found.protocolVersion >= 1,
              let id = UUID(uuidString: found.machineID),
              // Refuses control and invisible format characters too, which
              // could make one machine's name read as another's.
              let label = try? MachineIdentity.normalizedLabel(found.label),
              !found.build.isEmpty, found.build.utf8.count <= maxBuildLength,
              found.build.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 0x20 && $0.value < 0x7F })
        else { return nil }
        found.machineID = id.uuidString
        found.label = label
        return found
    }
}

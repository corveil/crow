import Foundation

/// A named group of sessions in the web sidebar (crow#1826), behind the
/// `threads.groups` trial flag.
///
/// Inside each status section, a group with members there draws as a
/// collapsible heading above the section's ungrouped rows. A group comes from
/// one of three places (``Origin``): crowd makes one for a session's parent or
/// for a ticket's epic when a session first qualifies (`SessionGroupRules` in
/// CrowEngine), or the operator makes one by hand.
public struct SessionGroup: Codable, Sendable, Equatable, Identifiable {
    /// Where a group came from.
    public enum Origin: String, Codable, Sendable, CaseIterable {
        /// Made for the session in ``SessionGroup/parentSessionID``, when the
        /// first session it spawned joined (`threads.lineage` records parents).
        case parent
        /// Made for the epic in ``SessionGroup/epicKey``, when the first
        /// session whose ticket has that epic joined.
        case epic
        /// Made by the operator: `crow group create` or the sidebar.
        case manual

        /// An origin this build doesn't know (one a later build added) reads
        /// as `manual`. The group and its members are kept, no rule prunes or
        /// fills it, and the operator can still rename or delete it. Dropping
        /// it would turn its members into moved-out records for good.
        public init(from decoder: Decoder) throws {
            self = Origin(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .manual
        }
    }

    public let id: UUID
    public var name: String
    public let origin: Origin
    /// `parent` groups: the session the group was made for. It need not be a
    /// member: a Manager parent keeps its place among the Managers.
    public let parentSessionID: UUID?
    /// `epic` groups: the epic's key, as the tracker gives it on the ticket
    /// (`AssignedIssue.parentKey`: `org/repo#N` or a Jira key).
    public let epicKey: String?
    public let createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        origin: Origin,
        parentSessionID: UUID? = nil,
        epicKey: String? = nil,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.origin = origin
        self.parentSessionID = parentSessionID
        self.epicKey = epicKey
        self.createdAt = createdAt
    }

    /// The longest group name, in characters.
    public static let maxNameLength = 120

    /// `raw` trimmed, or nil when it can't name a group: empty, longer than
    /// ``maxNameLength``, or holding a control character.
    public static func validName(_ raw: String) -> String? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= maxNameLength,
              !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return nil }
        return name
    }

    /// A name made from text crowd didn't choose (a session's name, an epic's
    /// title): control characters become spaces and it is cut to
    /// ``maxNameLength``. Falls back to `fallback` when nothing is left.
    public static func derivedName(_ raw: String?, fallback: String) -> String {
        let cleaned = String(String.UnicodeScalarView((raw ?? "").unicodeScalars.map {
            CharacterSet.controlCharacters.contains($0) ? " " : $0
        })).trimmingCharacters(in: .whitespacesAndNewlines)
        let name = cleaned.isEmpty ? fallback : cleaned
        return String(name.prefix(maxNameLength))
    }
}

/// Where one session sits (crow#1826). A session has a record once something
/// placed it: a join rule, or the operator. The join rules only ever consider
/// sessions with no record, so each applies once, and a session the operator
/// moved out (``groupID`` nil) stays out.
public struct SessionGroupMembership: Codable, Sendable, Equatable {
    /// What placed the session where it is.
    public enum Placement: String, Codable, Sendable {
        /// The parent rule: it joined its parent's group, or it is a work
        /// parent that joined the group made for its child.
        case parent
        /// The epic rule: it joined its ticket's epic's group.
        case epic
        /// The operator, from the CLI or the sidebar.
        case manual

        /// A placement this build doesn't know reads as `manual`, so the
        /// session keeps its group and no rule moves it.
        public init(from decoder: Decoder) throws {
            self = Placement(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .manual
        }
    }

    /// The group the session is in; nil when it is in none.
    public var groupID: UUID?
    public var placedBy: Placement

    public init(groupID: UUID?, placedBy: Placement) {
        self.groupID = groupID
        self.placedBy = placedBy
    }
}

/// Every group and every placed session (crow#1826): `sessionGroups` in
/// `store.json`.
///
/// Decoded leniently: an entry that doesn't decode is dropped, never the store
/// (`StoreData` decoding is all-or-nothing, and a failure there backs up the
/// whole store and starts empty). An origin or placement this build doesn't
/// know isn't a reason to drop one: it reads as `manual`.
public struct SessionGroupState: Codable, Sendable, Equatable {
    /// In creation order.
    public var groups: [SessionGroup]
    /// Keyed by session id.
    public var members: [UUID: SessionGroupMembership]

    public init(groups: [SessionGroup] = [], members: [UUID: SessionGroupMembership] = [:]) {
        self.groups = groups
        self.members = members
    }

    public var isEmpty: Bool { groups.isEmpty && members.isEmpty }

    /// The group `sessionID` is in, or nil. A membership naming a group that
    /// no longer exists reads as none.
    public func groupID(for sessionID: UUID) -> UUID? {
        guard let id = members[sessionID]?.groupID, group(id) != nil else { return nil }
        return id
    }

    public func group(_ id: UUID) -> SessionGroup? {
        groups.first { $0.id == id }
    }

    /// The sessions in `groupID`, in no particular order.
    public func memberIDs(of groupID: UUID) -> [UUID] {
        members.compactMap { $0.value.groupID == groupID ? $0.key : nil }
    }

    private enum CodingKeys: String, CodingKey { case groups, members }

    /// Decodes anything, keeping what it can read.
    private struct Lossy<T: Decodable>: Decodable {
        let value: T?
        init(from decoder: Decoder) throws { value = try? T(from: decoder) }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let rawGroups = (try? container.decodeIfPresent([Lossy<SessionGroup>].self, forKey: .groups)) ?? nil
        var seen: Set<UUID> = []
        groups = (rawGroups ?? []).compactMap(\.value).filter { seen.insert($0.id).inserted }
        let rawMembers = (try? container.decodeIfPresent(
            [String: Lossy<SessionGroupMembership>].self, forKey: .members)) ?? nil
        var members: [UUID: SessionGroupMembership] = [:]
        for (key, entry) in rawMembers ?? [:] {
            guard let id = UUID(uuidString: key), let membership = entry.value else { continue }
            members[id] = membership
        }
        self.members = members
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(groups, forKey: .groups)
        // Keyed by the id's string, so `store.json` holds an object, not the
        // [key, value, …] array a UUID-keyed dictionary encodes as.
        let byString = Dictionary(uniqueKeysWithValues: members.map { ($0.key.uuidString, $0.value) })
        try container.encode(byString, forKey: .members)
    }
}

import ArgumentParser
import CrowIPC
import Foundation

// Sidebar session groups (crow#1826) as CLI verbs. Inside each status section
// of the web sidebar, a group draws as a collapsible heading over its members.
// `list` reads `group-list`; the rest write through `group-create`,
// `group-rename`, `group-delete`, `group-add` and `group-remove`, the same
// RPCs the sidebar's row and heading menus call.

// MARK: - crow group

public struct GroupCommand: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "group",
        abstract: "Group sessions in the sidebar: list, create, rename, delete, add, remove",
        discussion: """
        A session is in at most one group. While the threads.groups trial flag \
        is on, crowd also places sessions itself, once each, the first time one \
        qualifies: a session whose parent session is recorded joins its \
        parent's group (made and named after the parent if needed; a work \
        parent joins it too, a Manager parent doesn't, and the primary Manager \
        doesn't count as a parent), and a session whose ticket has an epic \
        joins that epic's group. A session you move out of a group stays out. \
        Managers are never grouped. The verbs work with the flag off too; the \
        sidebar draws the groups only while it is on. list-sessions rows carry \
        group_id.
        """,
        subcommands: [GroupList.self, GroupCreate.self, GroupRename.self, GroupDelete.self,
                      GroupAdd.self, GroupRemove.self]
    )

    public init() {}
}

public struct GroupList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List every group with its members",
        discussion: """
        Each group has id, name, origin (parent, epic or manual), \
        parent_session_id (parent groups), epic_key (epic groups), created_at \
        and member_ids. enabled says whether the threads.groups trial flag is \
        on: whether crowd places sessions and the sidebar draws the groups.
        """
    )

    public init() {}

    public func run() throws {
        printJSON(try rpc("group-list"))
    }
}

public struct GroupCreate: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "create",
        abstract: "Make an empty group (crow group add puts sessions in it)"
    )

    @Option(name: .customLong("name"), help: "The group's name (1 to 120 characters)")
    var name: String

    public init() {}

    func params() -> [String: JSONValue] { ["name": .string(name)] }

    public func run() throws { printJSON(try rpc("group-create", params: params())) }
}

public struct GroupRename: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "rename",
        abstract: "Rename a group",
        discussion: """
        Any group can be renamed. It keeps its origin, so a renamed epic group \
        is still the one that epic's sessions join.
        """
    )

    @Option(name: .customLong("group"), help: "The group's id (crow group list)")
    var group: String

    @Argument(help: "The new name (1 to 120 characters)")
    var name: String

    public init() {}

    public func validate() throws { try validateUUID(group, label: "group UUID") }

    func params() -> [String: JSONValue] { ["group_id": .string(group), "name": .string(name)] }

    public func run() throws { printJSON(try rpc("group-rename", params: params())) }
}

public struct GroupDelete: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "delete",
        abstract: "Delete a group; its sessions are ungrouped and stay out of groups",
        discussion: """
        The sessions themselves are untouched. Each is out of every group, as \
        if moved out by hand, so crowd won't place it again. ungrouped lists them.
        """
    )

    @Option(name: .customLong("group"), help: "The group's id (crow group list)")
    var group: String

    public init() {}

    public func validate() throws { try validateUUID(group, label: "group UUID") }

    func params() -> [String: JSONValue] { ["group_id": .string(group)] }

    public func run() throws { printJSON(try rpc("group-delete", params: params())) }
}

/// The session ids `add` and `remove` take, checked.
func validateGroupSessions(_ sessions: [String]) throws {
    guard !sessions.isEmpty else { throw ValidationError("Name at least one --session") }
    for session in sessions { try validateUUID(session, label: "session UUID") }
}

public struct GroupAdd: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "add",
        abstract: "Put sessions in a group, moving any that are in another",
        discussion: """
        A session is in at most one group, so adding one that is in another \
        group moves it. All or nothing: an unknown session, or a Manager, \
        refuses the whole change.
        """
    )

    @Option(name: .customLong("group"), help: "The group's id (crow group list)")
    var group: String

    @Option(name: .customLong("session"), parsing: .upToNextOption,
            help: "Session UUIDs (--session A B or --session A --session B)")
    var sessions: [String] = []

    public init() {}

    public func validate() throws {
        try validateUUID(group, label: "group UUID")
        try validateGroupSessions(sessions)
    }

    func params() -> [String: JSONValue] {
        ["group_id": .string(group), "session_ids": .array(sessions.map { .string($0) })]
    }

    public func run() throws { printJSON(try rpc("group-add", params: params())) }
}

public struct GroupRemove: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Take sessions out of their groups; they stay out",
        discussion: """
        crowd won't place a removed session in a group again; only crow group \
        add (or the sidebar) puts it back. removed lists the sessions that were \
        in a group.
        """
    )

    @Option(name: .customLong("session"), parsing: .upToNextOption,
            help: "Session UUIDs (--session A B or --session A --session B)")
    var sessions: [String] = []

    public init() {}

    public func validate() throws { try validateGroupSessions(sessions) }

    func params() -> [String: JSONValue] { ["session_ids": .array(sessions.map { .string($0) })] }

    public func run() throws { printJSON(try rpc("group-remove", params: params())) }
}

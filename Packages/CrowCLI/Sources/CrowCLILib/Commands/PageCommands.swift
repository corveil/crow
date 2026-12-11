import ArgumentParser
import CrowCore
import CrowIPC
import Foundation

/// The `crow page` verb family (CROW-1712): the registry of decision pages
/// this machine published, at `{devRoot}/.claude/pages.json`.
///
/// `/crow-triage`, `/crow-backlog-brief` and `/crow-release-review` register
/// their page on every publish; `/crow-control-room` publishes one page that
/// lists them. `list` reads each page's local `items.json` and last decisions
/// read on every call, so `waiting` is current as of the skill's last read-back.
public struct Page: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "page",
        abstract: "Register and list the decision pages this machine published",
        subcommands: [PageRegister.self, PageList.self, PageGet.self, PageRemove.self]
    )

    public init() {}
}

public struct PageRegister: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "register",
        abstract: "Record a decision page, or update the one at the same URL",
        discussion: """
        Run it on every publish. The URL is the key: registering it again \
        updates the page in place, sets last_run to now, and replaces each \
        field whose flag you pass; a flag you leave out keeps what was stored. \
        --items is the page's local published/items.json (docs/decision-pages.md), \
        checked now. --decisions is where the skill reads the page's decisions \
        back (the ArtifactData out_dir's decisions/ folder, or one JSON file); it \
        may not exist yet. --session defaults to $CROW_SESSION_ID. Relative paths \
        resolve against this directory. Local only: the daemon reads the paths, \
        so it is refused over remote /rpc.
        """
    )

    @Option(name: .long, help: "The skill that publishes the page, e.g. crow-triage")
    var surface: String
    @Option(name: .long, help: "The page's claude.ai URL")
    var url: String
    @Option(name: .long, help: "The page's local published/items.json")
    var items: String?
    @Option(name: .long, help: "The page's last decisions read: a directory of <id>.json docs, or one JSON file")
    var decisions: String?
    @Option(name: .long, help: "The session that publishes it (default: $CROW_SESSION_ID)")
    var session: String?
    @Option(name: .long, help: "A title, for a page with no items.json")
    var title: String?

    public init() {}

    public func validate() throws {
        let page = try registration(
            environment: ProcessInfo.processInfo.environment,
            cwd: FileManager.default.currentDirectoryPath)
        do {
            _ = try PageRegistry.validated(page)
        } catch let error as PageRegistryError {
            throw ValidationError(error.errorDescription ?? "invalid page")
        }
        if let items = page.items { _ = try resolvedReadableFilePath(items) }
    }

    public func run() throws {
        let page = try registration(
            environment: ProcessInfo.processInfo.environment,
            cwd: FileManager.default.currentDirectoryPath)
        var params: [String: JSONValue] = [
            "url": .string(page.url),
            "surface": .string(page.surface),
        ]
        if let items = page.items { params["items"] = .string(items) }
        if let decisions = page.decisions { params["decisions"] = .string(decisions) }
        if let session = page.session { params["session"] = .string(session) }
        if let title = page.title { params["title"] = .string(title) }
        printJSON(try rpc("page-register", params: params))
    }

    /// The flags as a registration: paths made absolute against `cwd`, and the
    /// session from `$CROW_SESSION_ID` when `--session` is left out.
    func registration(environment: [String: String], cwd: String) throws -> PageRegistration {
        var sessionID = session
        if sessionID == nil, let fromEnv = environment["CROW_SESSION_ID"], UUID(uuidString: fromEnv) != nil {
            sessionID = fromEnv
        }
        return PageRegistration(
            url: url, surface: surface,
            items: items.map { absolutePath($0, cwd: cwd) },
            decisions: decisions.map { absolutePath($0, cwd: cwd) },
            session: sessionID, title: title)
    }
}

public struct PageList: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "list",
        abstract: "List the registered decision pages, newest run first",
        discussion: """
        Each page has surface, url, title, last_run, session (and session_name \
        while it exists), run_id and run_at from its items.json, item_count, \
        and waiting: the items with no decision in the last decisions read \
        (no doc, or no status and no note), with waiting_ids. decisions_at is \
        when that read happened; until one has, every item counts as waiting. \
        A page with no items.json has null counts; one whose items.json can't \
        be read says why in problem.
        """
    )

    @Option(name: .long, help: "Only pages from this skill, e.g. crow-backlog-brief")
    var surface: String?
    @Option(name: .long, help: "Only pages this session registered")
    var session: String?

    public init() {}

    public func validate() throws {
        do {
            if let surface { _ = try PageRegistry.validatedSurface(surface) }
            if let session { _ = try PageRegistry.validatedSession(session) }
        } catch let error as PageRegistryError {
            throw ValidationError(error.errorDescription ?? "invalid filter")
        }
    }

    public func run() throws {
        var params: [String: JSONValue] = [:]
        if let surface { params["surface"] = .string(surface) }
        if let session { params["session"] = .string(session) }
        printJSON(try rpc("page-list", params: params))
    }
}

public struct PageGet: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "get",
        abstract: "Show one registered page's items and the decision on each",
        discussion: """
        Prints page (the page as `crow page list` shows it) and items, in page \
        order: each is {id, waiting, decision, item}. item is the item as the \
        page's items.json holds it; decision is its decision doc from the last \
        read-back ({status, note, by, at}, plus ticket, result and corveil once \
        Claude acted), or null when it has none. waiting is true when the item \
        waits on a person, as list counts it. items is null when the page has \
        no readable items.json.
        """
    )

    @Option(name: .long, help: "The page's URL, as `crow page list` shows it")
    var url: String

    public init() {}

    public func validate() throws {
        do {
            _ = try PageRegistry.validatedURL(url)
        } catch let error as PageRegistryError {
            throw ValidationError(error.errorDescription ?? "invalid URL")
        }
    }

    public func run() throws {
        printJSON(try rpc("page-get", params: ["url": .string(url)]))
    }
}

public struct PageRemove: ParsableCommand {
    public static let configuration = CommandConfiguration(
        commandName: "remove",
        abstract: "Forget a registered page",
        discussion: """
        Removes the page from the registry only. The claude.ai page, its \
        decisions and the skill's folder are untouched; a later publish that \
        registers it again brings it back.
        """
    )

    @Option(name: .long, help: "The page's URL, as `crow page list` shows it")
    var url: String

    public init() {}

    public func validate() throws {
        do {
            _ = try PageRegistry.validatedURL(url)
        } catch let error as PageRegistryError {
            throw ValidationError(error.errorDescription ?? "invalid URL")
        }
    }

    public func run() throws {
        printJSON(try rpc("page-remove", params: ["url": .string(url)]))
    }
}

/// `path` made absolute against `cwd`, with `~` expanded and `..` resolved.
/// The daemon reads it, so a relative path must not reach it.
func absolutePath(_ path: String, cwd: String) -> String {
    var value = path.trimmingCharacters(in: .whitespacesAndNewlines)
    if value == "~" || value.hasPrefix("~/") {
        value = NSString(string: value).expandingTildeInPath
    }
    if !value.hasPrefix("/") {
        value = (cwd as NSString).appendingPathComponent(value)
    }
    return (value as NSString).standardizingPath
}
